package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"
)

const address = "127.0.0.1:8080"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "healthcheck" {
		client := http.Client{Timeout: 2 * time.Second}
		response, err := client.Get("http://" + address + "/healthz")
		if err != nil {
			log.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusOK {
			log.Fatalf("healthcheck: %s", response.Status)
		}
		return
	}
	if len(os.Args) != 1 {
		log.Fatal("usage: siphon-clips [healthcheck]")
	}

	ownerMedia := os.Getenv("SIPHON_OWNER_MEDIA") == "true"
	downloadDir := "/downloads"
	if dir := os.Getenv("DOWNLOAD_DIR"); ownerMedia && dir != "" {
		downloadDir = dir
	}
	downloads, err := os.OpenRoot(downloadDir)
	if err != nil {
		log.Fatal(err)
	}
	defer downloads.Close()

	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		log.Fatal(err)
	}
	application := &service{
		downloads:  downloads,
		ownerMedia: ownerMedia,
		scratch:    "/tmp",
		ffmpeg:     ffmpeg,
		clips:      make(chan struct{}, 1),
		subtitles:  make(chan struct{}, 4),
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	server := &http.Server{
		Addr:              address,
		Handler:           application,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      180 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    16 << 10,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if server.Shutdown(shutdown) != nil {
			server.Close()
		}
	}()
	log.Printf("Listening on %s", address)
	// Cancellation reaches active encoders before waiting for HTTP shutdown.
	if err := server.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
	<-stopped
}
