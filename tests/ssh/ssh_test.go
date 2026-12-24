// This loopback fixture accepts one temporary identity and responds with a
// fixed payload. It cannot run commands or connect to another network target.
package sshfixture

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// Limit cancellation to the process group created for this test. A timeout
// must also release a nested Rust test and its SSH client.
func isolatedCommand(ctx context.Context, name string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		if errors.Is(err, syscall.ESRCH) {
			return os.ErrProcessDone
		}
		return err
	}
	cmd.WaitDelay = 3 * time.Second
	return cmd
}

func TestCancelGroup(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	cmd := isolatedCommand(ctx, "/bin/cat")
	input, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer input.Close()
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	pid := cmd.Process.Pid
	cancel()
	if err = cmd.Wait(); err == nil {
		t.Fatal("expected cancellation")
	}
	if err = syscall.Kill(-pid, 0); !errors.Is(err, syscall.ESRCH) {
		t.Fatalf("fixture group was not reaped: %v", err)
	}
}

func TestIsolatedForward(t *testing.T) {
	home := t.TempDir()
	save := func(name string, data []byte) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(home, name), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	newKey := func(file string) ssh.Signer {
		t.Helper()
		_, key, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		signer, err := ssh.NewSignerFromKey(key)
		if err != nil {
			t.Fatal(err)
		}
		if file != "" {
			block, err := ssh.MarshalPrivateKey(key, "local fixture")
			if err != nil {
				t.Fatal(err)
			}
			save(file, pem.EncodeToMemory(block))
		}
		return signer
	}

	host := newKey("")
	user := newKey("test_key").PublicKey().Marshal()
	wrong := newKey("other_key")
	config := &ssh.ServerConfig{
		PublicKeyCallback: func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() != "fixture" || !bytes.Equal(key.Marshal(), user) {
				return nil, errors.New("fixture identity required")
			}
			return &ssh.Permissions{}, nil
		},
	}
	config.AddHostKey(host)

	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
	prefix := []byte("[127.0.0.1]:" + port + " ")
	save("trusted", append(prefix, ssh.MarshalAuthorizedKey(host.PublicKey())...))
	save("mismatch", append(prefix, ssh.MarshalAuthorizedKey(wrong.PublicKey())...))
	save("empty", nil)

	var clients, accepted, channels atomic.Int32
	var workers sync.WaitGroup
	workers.Go(func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			clients.Add(1)
			workers.Go(func() {
				defer raw.Close()
				_ = raw.SetDeadline(time.Now().Add(10 * time.Second))
				conn, incoming, requests, err := ssh.NewServerConn(raw, config)
				if err != nil {
					return
				}
				accepted.Add(1)
				defer conn.Close()
				workers.Go(func() { ssh.DiscardRequests(requests) })
				for ch := range incoming {
					var target struct {
						Host       string
						Port       uint32
						Origin     string
						OriginPort uint32
					}
					if ch.ChannelType() != "direct-tcpip" || ssh.Unmarshal(ch.ExtraData(), &target) != nil ||
						target.Host != "db.fixture.invalid" || target.Port != 3306 || target.Origin != "127.0.0.1" {
						t.Error("unexpected SSH request")
						_ = ch.Reject(ssh.Prohibited, "unexpected target")
						continue
					}
					pipe, req, err := ch.Accept()
					if err != nil {
						continue
					}
					channels.Add(1)
					workers.Go(func() { ssh.DiscardRequests(req) })
					_, _ = pipe.Write([]byte("fixture"))
					_ = pipe.Close()
				}
			})
		}
	})

	ctx, stop := context.WithTimeout(context.Background(), 90*time.Second)
	defer stop()
	cmd := isolatedCommand(ctx, "cargo", "test", "--locked", "--release", "--",
		"--ignored", "--exact", "db::tunnel_tests::isolated_forward")
	cmd.Dir = "../.."
	cmd.Env = append(os.Environ(), "SQLPIER_TEST_SSH_HOME="+home, "SQLPIER_TEST_SSH_PORT="+port,
		"CARGO_NET_OFFLINE=true", "MACOSX_DEPLOYMENT_TARGET=13.0")
	out, err := cmd.CombinedOutput()
	_ = listener.Close()
	workers.Wait()
	if err != nil || !bytes.Contains(out, []byte("1 passed")) {
		t.Fatalf("Rust forwarding test failed: %v\n%s", err, out)
	}
	if clients.Load() != 4 || accepted.Load() != 1 || channels.Load() < 1 {
		t.Fatalf("connections %d, authenticated %d, forwards %d", clients.Load(), accepted.Load(), channels.Load())
	}
	t.Log("Unknown host, changed key and wrong identity rejected. Trusted tunnel, fixed destination and cleanup OK.")
}
