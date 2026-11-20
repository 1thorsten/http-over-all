package action

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"sync"
	"syscall"
	"time"
)

const (
	updateTimeout = 10 * time.Minute
	docRoot       = "/var/www/html"
)

type updateCall struct {
	done chan struct{} // wird nach Abschluss geschlossen
	out  []byte
	err  error
}

type updater struct {
	mu         sync.Mutex
	lockSec    int64
	lastUpdate time.Time
	running    *updateCall
	newCmd     func(ctx context.Context) *exec.Cmd
}

func sudoUpdateCmd(ctx context.Context) *exec.Cmd {
	return exec.CommandContext(ctx, "sudo", "/scripts/force-update.sh")
}

func (u *updater) run(c *updateCall) {
	ctx, cancel := context.WithTimeout(context.Background(), updateTimeout)
	defer cancel()

	cmd := u.newCmd(ctx)
	cmd.WaitDelay = 5 * time.Second
	c.out, c.err = cmd.CombinedOutput()
	if c.err != nil {
		log.Printf("force-update failed: %v", c.err)
	}

	u.mu.Lock()
	u.lastUpdate = time.Now()
	u.running = nil
	u.mu.Unlock()

	close(c.done)
}

func (u *updater) handle(w http.ResponseWriter, r *http.Request) {
	start := time.Now()

	u.mu.Lock()
	c := u.running
	owner := false

	if c == nil {
		if !u.lastUpdate.IsZero() {
			diff := int64(time.Since(u.lastUpdate).Seconds())
			if diff <= u.lockSec {
				u.mu.Unlock()
				msg := fmt.Sprintf("avoid executing force-update.sh (previous call was %d second(s) ago; lock_sec: %d)", diff, u.lockSec)
				log.Println(msg)
				_, _ = w.Write([]byte(msg))
				return
			}
		}
		c = &updateCall{done: make(chan struct{})}
		u.running = c
		owner = true
		go u.run(c) // läuft entkoppelt vom Request weiter
	} else {
		log.Printf("- %v - %v - update already running, waiting...", r.RemoteAddr, r.RequestURI)
	}
	u.mu.Unlock()

	select {
	case <-r.Context().Done():
		log.Printf("- %v - %v - client canceled after %s", r.RemoteAddr, r.RequestURI, time.Since(start))
		http.Error(w, "Client canceled the connection", http.StatusRequestTimeout)
		return
	case <-c.done:
	}

	if c.err != nil {
		http.Error(w, "500 - Could not run /force-update -> "+c.err.Error(), http.StatusInternalServerError)
		return
	}
	if owner {
		_, _ = w.Write(c.out)
	} else {
		_, _ = w.Write([]byte("force-update completed"))
	}
	log.Printf("- %v - %v (%s)", r.RemoteAddr, r.RequestURI, time.Since(start))
}

func Serve(addr *string) {
	u := &updater{lockSec: 16, newCmd: sudoUpdateCmd}

	if v, ok := os.LookupEnv("FORCE_UPDATE_LOCK"); ok {
		if n, err := strconv.ParseInt(v, 10, 64); err != nil {
			log.Printf("could not convert FORCE_UPDATE_LOCK (val: %s), so take default -> %d", v, u.lockSec)
		} else {
			u.lockSec = n
		}
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/force-update", u.handle)
	mux.HandleFunc("/force-update/", u.handle)
	mux.Handle("/", http.FileServer(http.Dir(docRoot)))

	srv := &http.Server{
		Addr:              *addr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	go func() {
		<-ctx.Done()
		shCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_ = srv.Shutdown(shCtx)
	}()

	log.Printf("doclig is listening on %s for http-requests", *addr)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
