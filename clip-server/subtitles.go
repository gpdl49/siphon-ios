package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"path"
	"slices"
	"strings"
	"unicode/utf8"
)

const maxSubtitleBytes = 4 << 20

func findSubtitles(ctx context.Context, root *os.Root, filename string) []byte {
	stem := strings.TrimSuffix(filename, path.Ext(filename))
	for _, candidate := range []string{stem + ".vtt", filename + ".vtt", stem + ".en.vtt"} {
		if data := readVTT(root, candidate); data != nil {
			return data
		}
	}

	directory, err := root.Open(path.Dir(filename))
	if err != nil {
		return nil
	}
	defer directory.Close()

	// yt-dlp writes stem.language.vtt. Bound enumeration and prefer English
	// variants, then use lexical order so the result does not depend on NFS order.
	prefix := path.Base(stem) + "."
	var english, other []string
	for batches := 0; batches < 128 && ctx.Err() == nil; batches++ {
		entries, err := directory.ReadDir(256)
		for _, entry := range entries {
			name := entry.Name()
			language, prefixed := strings.CutPrefix(name, prefix)
			language, suffixed := strings.CutSuffix(language, ".vtt")
			if !prefixed || !suffixed || !languageCode(language) {
				continue
			}
			if strings.HasPrefix(strings.ToLower(language), "en-") {
				english = append(english, name)
			} else {
				other = append(other, name)
			}
		}
		if err != nil {
			break
		}
	}
	slices.Sort(english)
	slices.Sort(other)
	for _, group := range [][]string{english, other} {
		for _, candidate := range group {
			if ctx.Err() != nil {
				return nil
			}
			if data := readVTT(root, path.Join(path.Dir(filename), candidate)); data != nil {
				return data
			}
		}
	}
	return nil
}

func languageCode(code string) bool {
	if len(code) == 0 || len(code) > 35 {
		return false
	}
	for _, ch := range code {
		if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') {
			return false
		}
	}
	return true
}

func readVTT(root *os.Root, filename string) []byte {
	file, info, err := openDownload(root, filename)
	if err != nil {
		return nil
	}
	defer file.Close()
	if info.Size() > maxSubtitleBytes {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(file, maxSubtitleBytes+1))
	if err != nil || len(data) > maxSubtitleBytes || !utf8.Valid(data) {
		return nil
	}
	content := bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	signature, ok := bytes.CutPrefix(content, []byte("WEBVTT"))
	if !ok || (len(signature) > 0 && !strings.ContainsRune(" \t\r\n", rune(signature[0]))) {
		return nil
	}
	return data
}
