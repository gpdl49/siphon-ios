package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"mime"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func testService(t *testing.T) *service {
	t.Helper()
	root, err := os.OpenRoot(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { root.Close() })
	ffmpeg, _ := exec.LookPath("ffmpeg")
	return &service{downloads: root, scratch: t.TempDir(), ffmpeg: ffmpeg, clips: make(chan struct{}, 1), subtitles: make(chan struct{}, 4)}
}

func postClip(s *service, body string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodPost, "/clips", strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	s.ServeHTTP(response, request)
	return response
}

func TestRoutesAndValidation(t *testing.T) {
	s := testService(t)
	for _, test := range []struct {
		method, path, contentType string
		want                      int
	}{
		{"GET", "/healthz", "", 200},
		{"GET", "/clips", "", 405},
		{"POST", "/clips/subtitles", "", 405},
		{"GET", "/clips/subtitles?filename=one.mp4&filename=two.mp4", "", 400},
		{"GET", "/clips/subtitles?filename=%2E%2E%2Fsecret.mp4", "", 400},
		{"POST", "/clips", "text/plain", 415},
		{"POST", "/clips/", "application/json", 404},
	} {
		request := httptest.NewRequest(test.method, test.path, nil)
		request.Header.Set("Content-Type", test.contentType)
		response := httptest.NewRecorder()
		s.ServeHTTP(response, request)
		if response.Code != test.want {
			t.Errorf("%s %s: got %d, want %d", test.method, test.path, response.Code, test.want)
		}
	}
	for _, body := range []string{
		`{"filename":"missing.mp4","start":null,"end":1}`,
		`{"filename":"missing.mp4","end":1}`,
		`{"filename":"missing.mp4","start":"0","end":1}`,
		`{"filename":"missing.mp4","start":-1,"end":1}`,
		`{"filename":"missing.mp4","start":1,"end":1}`,
		`{"filename":"missing.mp4","start":0,"end":300.001}`,
		`{"filename":"missing.mp4","start":0,"end":1e308}`,
		`{"filename":"missing.mp4","start":0,"end":1}{}`,
		`{"filename":"missing.mp4","start":0,"end":1,"unknown":1}`,
		`{"filename":"../escape.mp4","start":0,"end":1}`,
		`{"filename":"nested/../escape.mp4","start":0,"end":1}`,
		`{"filename":"/absolute.mp4","start":0,"end":1}`,
		`{"filename":"https://example.test/movie.mp4","start":0,"end":1}`,
		`{"filename":"video.m3u8","start":0,"end":1}`,
	} {
		if response := postClip(s, body); response.Code != 400 {
			t.Errorf("%s: got %d, want 400", body, response.Code)
		}
	}
	if response := postClip(s, strings.Repeat(" ", maxBody+1)); response.Code != 413 {
		t.Errorf("oversize body: got %d, want 413", response.Code)
	}
	if response := postClip(s, `{"filename":"missing.mp4","start":0,"end":300}`); response.Code != 404 {
		t.Errorf("missing video: got %d, want 404", response.Code)
	}
	s.clips <- struct{}{}
	response := postClip(s, `{"filename":"video.mp4","start":0,"end":1}`)
	<-s.clips
	if response.Code != 503 || response.Header().Get("Retry-After") == "" {
		t.Errorf("busy: got %d with %v", response.Code, response.Header())
	}
}

func TestSubtitlesAndFilesystemBoundary(t *testing.T) {
	s := testService(t)
	filename := "sub/雪 + 10% [x].mp4"
	if err := s.downloads.Mkdir("sub", 0700); err != nil {
		t.Fatal(err)
	}
	write := func(name, content string) {
		t.Helper()
		if err := s.downloads.WriteFile(name, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	read := func(name string) *httptest.ResponseRecorder {
		t.Helper()
		request := httptest.NewRequest("GET", "/clips/subtitles?filename="+url.QueryEscape(name), nil)
		response := httptest.NewRecorder()
		s.ServeHTTP(response, request)
		return response
	}
	write(filename, "placeholder")
	write("sub/雪 + 10% [x].de.vtt", "WEBVTT\n\nGerman")
	write("sub/雪 + 10% [x].en-GB.vtt", "\ufeffWEBVTT\r\n\r\nEnglish")
	write("sub/雪 + 10% [x].vtt", "<html>invalid")
	response := read(filename)
	if response.Code != 200 || response.Header().Get("Content-Type") != "text/vtt; charset=utf-8" ||
		response.Body.String() != "\ufeffWEBVTT\r\n\r\nEnglish" {
		t.Fatalf("subtitle: got %d %v %q", response.Code, response.Header(), response.Body.String())
	}
	write("sub/雪 + 10% [x].vtt", "WEBVTT\n\nExact")
	if response := read(filename); response.Body.String() != "WEBVTT\n\nExact" {
		t.Fatalf("exact subtitle: %d %q", response.Code, response.Body.String())
	}
	write("other.mp4", "placeholder")
	if response := read("other.mp4"); response.Code != 404 {
		t.Errorf("no subtitles: got %d", response.Code)
	}
	external := filepath.Join(t.TempDir(), "external.vtt")
	if err := os.WriteFile(external, []byte("WEBVTT\n\nSecret"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := s.downloads.Symlink(external, "other.vtt"); err != nil {
		t.Fatal(err)
	}
	if response := read("other.mp4"); response.Code != 404 {
		t.Errorf("external subtitle: got %d", response.Code)
	}
	if err := s.downloads.Symlink(external, "escape.mp4"); err != nil {
		t.Fatal(err)
	}
	if response := postClip(s, `{"filename":"escape.mp4","start":0,"end":1}`); response.Code != 404 {
		t.Errorf("external video: got %d", response.Code)
	}
}

func TestOwnerMediaConfinement(t *testing.T) {
	s := testService(t)
	s.ownerMedia = true
	base := ".metube-oidc/media/"
	owner := strings.Repeat("a", 64)
	other := strings.Repeat("b", 64)
	write := func(name, contents string) {
		t.Helper()
		if err := s.downloads.MkdirAll(filepath.Dir(name), 0700); err != nil {
			t.Fatal(err)
		}
		if err := s.downloads.WriteFile(name, []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	symlink := func(target, name string) {
		t.Helper()
		if err := s.downloads.Symlink(target, name); err != nil {
			t.Fatal(err)
		}
	}
	subtitles := func(name string) *httptest.ResponseRecorder {
		response := httptest.NewRecorder()
		s.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/clips/subtitles?filename="+url.QueryEscape(name), nil))
		return response
	}
	clip := func(name string) int {
		return postClip(s, fmt.Sprintf(`{"filename":%q,"start":0,"end":1}`, name)).Code
	}
	write(base+owner+"/nested/own.mp4", "")
	write(base+owner+"/nested/own.en-GB.vtt", "WEBVTT\n\nOwn subtitles")
	write(base+other+"/secret.mp4", "")
	write(base+other+"/secret.vtt", "WEBVTT\n\nOther owner's subtitles")
	write(base+owner+"/no-subtitles.mp4", "")
	write("legacy.mp4", "")
	symlink("../"+other+"/secret.mp4", base+owner+"/escape.mp4")
	symlink("../"+other+"/secret.vtt", base+owner+"/no-subtitles.vtt")
	symlink("../"+other+"/secret.vtt", base+owner+"/no-subtitles.en-GB.vtt")
	alias := strings.Repeat("c", 64)
	symlink(other, base+alias)
	for _, name := range []string{"legacy.mp4", base + owner + "/escape.mp4", base + alias + "/secret.mp4", base + strings.ToUpper(owner) + "/nested/own.mp4"} {
		if got := clip(name); got != http.StatusNotFound {
			t.Errorf("clip %q: got %d", name, got)
		}
		if got := subtitles(name).Code; got != http.StatusNotFound {
			t.Errorf("subtitles %q: got %d", name, got)
		}
	}
	if got := clip(base + owner + "/nested/own.mp4"); got != http.StatusUnprocessableEntity {
		t.Errorf("owner clip: got %d, want empty-file error", got)
	}
	if got := subtitles(base + owner + "/nested/own.mp4"); got.Code != http.StatusOK || got.Body.String() != "WEBVTT\n\nOwn subtitles" {
		t.Errorf("owner subtitles: got %d %q", got.Code, got.Body.String())
	}
	if got := subtitles(base + owner + "/no-subtitles.mp4").Code; got != http.StatusNotFound {
		t.Errorf("cross-owner VTT: got %d", got)
	}
}

func TestOwnerMediaRejectsSymlinkedPrefix(t *testing.T) {
	owner := strings.Repeat("a", 64)
	for _, prefix := range []string{".metube-oidc", ".metube-oidc/media"} {
		t.Run(prefix, func(t *testing.T) {
			s := testService(t)
			real := ".metube-oidc/media/" + owner
			if err := s.downloads.MkdirAll(real, 0700); err != nil {
				t.Fatal(err)
			}
			if err := s.downloads.Rename(prefix, prefix+"-real"); err != nil {
				t.Fatal(err)
			}
			if err := s.downloads.Symlink(filepath.Base(prefix)+"-real", prefix); err != nil {
				t.Fatal(err)
			}
			s.ownerMedia = true
			if root, _, err := s.mediaRoot(real + "/video.mp4"); err == nil {
				root.Close()
				t.Fatal("opened symlinked prefix")
			}
		})
	}
}

func TestClipWithFFmpeg(t *testing.T) {
	s := testService(t)
	probe, _ := exec.LookPath("ffprobe")
	if s.ffmpeg == "" || probe == "" {
		t.Skip("ffmpeg and ffprobe are required for the integration test")
	}
	filename := "Fixture + 10% [x].mp4"
	source := filepath.Join(s.downloads.Name(), filename)
	runTool(t, s.ffmpeg, "-hide_banner", "-loglevel", "error",
		"-f", "lavfi", "-i", "color=red:s=160x90:r=25:d=1",
		"-f", "lavfi", "-i", "color=blue:s=160x90:r=25:d=3",
		"-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
		"-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]", "-map", "[v]", "-map", "2:a",
		"-shortest", "-c:v", "libx264", "-c:a", "aac", source)
	baseline, err := os.ReadFile(source)
	if err != nil {
		t.Fatal(err)
	}

	response := postClip(s, fmt.Sprintf(`{"filename":%q,"start":1.2,"end":2.7}`, filename))
	if response.Code != 200 {
		t.Fatalf("clip: %d %s", response.Code, response.Body.String())
	}
	mediaType, _, err := mime.ParseMediaType(response.Header().Get("Content-Type"))
	if err != nil || mediaType != "video/mp4" || response.Header().Get("Content-Length") != strconv.Itoa(response.Body.Len()) {
		t.Fatalf("clip headers: %v", response.Header())
	}

	result := filepath.Join(t.TempDir(), "result.mp4")
	if err := os.WriteFile(result, response.Body.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	var metadata struct {
		Streams []struct {
			Codec string `json:"codec_name"`
		}
		Format struct {
			Duration string
		}
	}
	if err := json.Unmarshal(runTool(t, probe, "-v", "error", "-show_streams", "-show_format", "-of", "json", result), &metadata); err != nil {
		t.Fatal(err)
	}
	duration, err := strconv.ParseFloat(metadata.Format.Duration, 64)
	if err != nil || duration < 1.45 || duration > 1.55 || len(metadata.Streams) != 2 ||
		metadata.Streams[0].Codec != "h264" || metadata.Streams[1].Codec != "aac" {
		t.Fatalf("unexpected clip metadata: %+v", metadata)
	}
	pixel := runTool(t, s.ffmpeg, "-v", "error", "-i", result, "-frames:v", "1",
		"-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", "-")
	if len(pixel) != 3 || pixel[2] < 200 || pixel[0] > 30 {
		t.Fatalf("first clip frame should be blue: %v", pixel)
	}
	current, err := os.ReadFile(source)
	if err != nil || !bytes.Equal(baseline, current) {
		t.Fatal("source changed")
	}

	// An interval past EOF and a renamed playlist must fail without returning MP4 bytes.
	if response := postClip(s, fmt.Sprintf(`{"filename":%q,"start":8,"end":9}`, filename)); response.Code != 422 {
		t.Errorf("past EOF: %d", response.Code)
	}
	playlist := fmt.Sprintf("#EXTM3U\n#EXTINF:5,\n%s\n#EXT-X-ENDLIST\n", source)
	if err := s.downloads.WriteFile("playlist.mp4", []byte(playlist), 0600); err != nil {
		t.Fatal(err)
	}
	if response := postClip(s, `{"filename":"playlist.mp4","start":0,"end":1}`); response.Code != 422 {
		t.Errorf("playlist: %d", response.Code)
	}
	entries, err := os.ReadDir(s.scratch)
	if err != nil || len(entries) != 0 {
		t.Fatalf("scratch directory contains %v, error %v", entries, err)
	}
}

func runTool(t *testing.T, executable string, args ...string) []byte {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, executable, args...).Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			t.Fatalf("%s: %v\n%s", executable, err, exit.Stderr)
		}
		t.Fatal(err)
	}
	return output
}
