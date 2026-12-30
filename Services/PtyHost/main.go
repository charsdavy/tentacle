package main

import (
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	listen := flag.String("listen", "", "Unix domain socket path to listen on")
	tokenFile := flag.String("token-file", "", "Path to 0600 bearer token file")
	pidFile := flag.String("pid-file", "", "Optional PID file path")
	idleTimeoutMs := flag.Int("idle-timeout-ms", 15000, "Auto-exit idle timeout in milliseconds when no controller and no alive PTYs")
	stdio := flag.Bool("stdio", false, "Run in single-controller stdin/stdout bridge mode")
	flag.Parse()

	cfg := serverConfig{
		ListenPath:  *listen,
		TokenFile:   *tokenFile,
		PidFile:     *pidFile,
		IdleTimeout: time.Duration(*idleTimeoutMs) * time.Millisecond,
		StdioMode:   *stdio,
	}

	srv, err := newPtyHostServer(cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tentacle-pty-host: %v\n", err)
		os.Exit(1)
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		srv.triggerShutdown()
	}()

	if cfg.StdioMode {
		if err := srv.RunStdio(os.Stdin, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "tentacle-pty-host stdio: %v\n", err)
			os.Exit(1)
		}
		return
	}

	if err := srv.RunUnix(); err != nil {
		fmt.Fprintf(os.Stderr, "tentacle-pty-host: %v\n", err)
		os.Exit(1)
	}
}
