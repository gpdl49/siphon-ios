package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log"
	"math"
	"mime"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
)

const (
	maxBody        = 8 << 10
	maxClipBytes   = 160 << 20
	maxSourceBytes = 32 << 30
	maxClipTime    = 300 * time.Second
	maxSourceTime  = 7 * 24 * time.Hour
	renderTimeout  = 120 * time.Second
)

type service struct {
	downloads  *os.Root
	ownerMedia bool
	scratch    string
	ffmpeg     string
	clips      chan struct{}
	subtitles  chan struct{}
}

type clipRequest struct {
	Filename string   `json:"filename"`
	Start    *float64 `json:"start"`
	End      *float64 `json:"end"`
}

func (s *service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")

	var method string
	var handler http.HandlerFunc
	switch r.URL.Path {
	case "/healthz":
		method = http.MethodGet
		handler = func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusOK)
		}
	case "/clips":
		method, handler = http.MethodPost, s.clip
	case "/clips/subtitles":
		method, handler = http.MethodGet, s.subtitle
	default:
		http.NotFound(w, r)
		return
	}
	if r.Method != method {
		w.Header().Set("Allow", method)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	handler(w, r)
}

func (s *service) clip(w http.ResponseWriter, r *http.Request) {
	contentType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || contentType != "application/json" {
		http.Error(w, "expected application/json", http.StatusUnsupportedMediaType)
		return
	}

	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
			return
		}
		http.Error(w, "could not read request body", http.StatusBadRequest)
		return
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	var request clipRequest
	if err := decoder.Decode(&request); err != nil || decoder.Decode(new(any)) != io.EOF {
		http.Error(w, "invalid clip request", http.StatusBadRequest)
		return
	}
	if !validFilename(request.Filename) || request.Start == nil || request.End == nil {
		http.Error(w, "filename, start and end are required", http.StatusBadRequest)
		return
	}
	start, duration, ok := clipTimes(*request.Start, *request.End)
	if !ok {
		http.Error(w, "invalid clip interval (maximum 300 seconds)", http.StatusBadRequest)
		return
	}
	if !acquire(s.clips, w) {
		return
	}
	defer func() { <-s.clips }()

	root, filename, err := s.mediaRoot(request.Filename)
	if err != nil {
		http.Error(w, "video not found", http.StatusNotFound)
		return
	}
	if root != s.downloads {
		defer root.Close()
	}
	source, info, err := openDownload(root, filename)
	if err != nil {
		http.Error(w, "video not found", http.StatusNotFound)
		return
	}
	defer source.Close()
	if info.Size() == 0 || info.Size() > maxSourceBytes {
		http.Error(w, "video size is outside the supported range", http.StatusUnprocessableEntity)
		return
	}

	directory, err := os.MkdirTemp(s.scratch, "siphon-clip-")
	if err != nil {
		log.Printf("Could not create clip scratch directory: %v", err)
		http.Error(w, "clip storage unavailable", http.StatusServiceUnavailable)
		return
	}
	defer os.RemoveAll(directory)
	output := filepath.Join(directory, "clip.mp4")
	if !s.render(w, r, source, output, start, duration) {
		return
	}
	result, err := os.Open(output)
	if err != nil {
		http.Error(w, "clip encoder produced no output", http.StatusUnprocessableEntity)
		return
	}
	defer result.Close()
	info, err = result.Stat()
	if err != nil || info.Size() == 0 || info.Size() >= maxClipBytes {
		http.Error(w, "clip output is outside the supported range", http.StatusUnprocessableEntity)
		return
	}
	w.Header().Set("Content-Type", "video/mp4")
	w.Header().Set("Content-Length", strconv.FormatInt(info.Size(), 10))
	_, _ = io.CopyN(w, result, info.Size())
}

func clipTimes(start, end float64) (time.Duration, time.Duration, bool) {
	if start < 0 || end <= start || end > maxSourceTime.Seconds() || end-start > maxClipTime.Seconds() {
		return 0, 0, false
	}
	from := time.Duration(math.Round(start*1e6)) * time.Microsecond
	to := time.Duration(math.Round(end*1e6)) * time.Microsecond
	return from, to - from, to > from
}

func validFilename(filename string) bool {
	if !fs.ValidPath(filename) || len(filename) > 4096 || strings.ContainsFunc(filename, func(r rune) bool {
		return r == '\\' || unicode.IsControl(r)
	}) {
		return false
	}
	switch strings.ToLower(path.Ext(filename)) {
	case ".mp4", ".m4v", ".mov", ".webm", ".mkv", ".avi", ".ts", ".m2ts", ".mpeg", ".mpg", ".flv", ".wmv", ".ogv":
		return true
	}
	return false
}

func (s *service) mediaRoot(filename string) (*os.Root, string, error) {
	if !s.ownerMedia {
		return s.downloads, filename, nil
	}
	parts := strings.SplitN(filename, "/", 4)
	if len(parts) != 4 || parts[0] != ".metube-oidc" || parts[1] != "media" ||
		len(parts[2]) != 64 || strings.Trim(parts[2], "0123456789abcdef") != "" {
		return nil, "", fs.ErrInvalid
	}
	root := s.downloads
	for _, part := range parts[:3] {
		next, err := openDirectoryRoot(root, part)
		if root != s.downloads {
			root.Close()
		}
		if err != nil {
			return nil, "", err
		}
		root = next
	}
	return root, parts[3], nil
}

func openDirectoryRoot(root *os.Root, name string) (*os.Root, error) {
	before, err := root.Lstat(name)
	if err != nil || !before.IsDir() {
		return nil, fs.ErrInvalid
	}
	child, err := root.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	// Compare with the opened directory itself in case the entry was replaced.
	opened, err := child.Stat(".")
	if err != nil || !os.SameFile(before, opened) {
		child.Close()
		return nil, fs.ErrInvalid
	}
	return child, nil
}

func openDownload(root *os.Root, filename string) (*os.File, fs.FileInfo, error) {
	// os.Root confines symlinks to the selected directory. Inspect the
	// same descriptor handed to ffmpeg, even if MeTube replaces the directory entry.
	file, err := root.OpenFile(filename, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, err
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		file.Close()
		return nil, nil, fs.ErrInvalid
	}
	return file, info, nil
}

func acquire(slots chan struct{}, w http.ResponseWriter) bool {
	select {
	case slots <- struct{}{}:
		return true
	default:
		w.Header().Set("Retry-After", "5")
		http.Error(w, "service busy, retry later", http.StatusServiceUnavailable)
		return false
	}
}

func (s *service) render(w http.ResponseWriter, r *http.Request, source *os.File, output string, start, duration time.Duration) bool {
	ctx, cancel := context.WithTimeout(r.Context(), renderTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, s.ffmpeg,
		"-hide_banner", "-nostdin", "-loglevel", "error", "-xerror",
		"-max_alloc", "134217728", "-filter_threads", "1",
		"-protocol_whitelist", "fd",
		"-format_whitelist", "mov,matroska,webm,avi,mpegts,mpeg,flv,asf,ogg",
		"-probesize", "10000000", "-analyzeduration", "5000000",
		"-threads", "2", "-max_pixels", "16777216",
		"-ss", strconv.FormatFloat(start.Seconds(), 'f', 6, 64), "-i", "fd:",
		"-t", strconv.FormatFloat(duration.Seconds(), 'f', 6, 64),
		"-map", "0:V:0", "-map", "0:a:0?", "-map_metadata", "-1", "-map_chapters", "-1",
		"-vf", "scale=w='min(iw,if(gte(iw,ih),1920,1080))':h='min(ih,if(gte(iw,ih),1080,1920))':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p",
		"-fpsmax", "30", "-c:v", "libx264", "-threads:v", "2", "-preset", "veryfast",
		"-crf", "23", "-maxrate", "3500k", "-bufsize", "3500k",
		"-c:a", "aac", "-ac", "2", "-ar", "48000", "-b:a", "128k",
		"-abort_on", "empty_output_stream", "-fs", strconv.Itoa(maxClipBytes),
		"-movflags", "+faststart", "-f", "mp4", "-n", output)
	command.Stdin = source // fd: is seekable on regular files and receives no path.
	command.WaitDelay = 2 * time.Second
	// Discard child diagnostics. Probe/parser messages can contain media-controlled text.
	err := command.Run()
	switch {
	case r.Context().Err() != nil:
		return false
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		http.Error(w, "clip encoding timed out", http.StatusGatewayTimeout)
	case err != nil:
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			http.Error(w, "could not decode or trim video", http.StatusUnprocessableEntity)
		} else {
			log.Printf("Could not start clip encoder: %v", err)
			http.Error(w, "clip encoder unavailable", http.StatusServiceUnavailable)
		}
	default:
		return true
	}
	return false
}

func (s *service) subtitle(w http.ResponseWriter, r *http.Request) {
	query, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil || len(query["filename"]) != 1 || !validFilename(query.Get("filename")) {
		http.Error(w, "invalid filename", http.StatusBadRequest)
		return
	}
	filename := query.Get("filename")
	if !acquire(s.subtitles, w) {
		return
	}
	defer func() { <-s.subtitles }()

	root, filename, err := s.mediaRoot(filename)
	if err != nil {
		http.Error(w, "video not found", http.StatusNotFound)
		return
	}
	if root != s.downloads {
		defer root.Close()
	}
	video, _, err := openDownload(root, filename)
	if err != nil {
		http.Error(w, "video not found", http.StatusNotFound)
		return
	}
	video.Close()

	data := findSubtitles(r.Context(), root, filename)
	if data == nil {
		http.Error(w, "subtitles not found", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "text/vtt; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	_, _ = w.Write(data)
}
