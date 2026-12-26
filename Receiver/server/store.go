package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"sync"
	"syscall"
)

const partBytes int64 = 64 << 20
const maxVideoBytes int64 = 1 << 40

var (
	videoName   = regexp.MustCompile("^ClipDock_([0-9]{4})(0[1-9]|1[0-2])[0-9]{2}_[0-9]{6}_[a-f0-9]{64}[.](mov|mp4|m4v|avi|3gp|mpg|mpeg|m2ts|mts|qt)$")
	digestText  = regexp.MustCompile("^[a-f0-9]{64}$")
	errConflict = errors.New("existing file or part differs")
	errDigest   = errors.New("checksum mismatch")
	errOffline  = errors.New("destination is offline")
)

type volume struct {
	path, id string
	info     os.FileInfo
	mu       sync.Mutex
}

type chunk struct {
	name, month, digest string
	total, offset, size int64
	index               int
}

type manifest struct {
	Bytes int64
	Parts map[int]string
}

func parseChunk(r *http.Request) (chunk, bool) {
	name := r.PathValue("name")
	match := videoName.FindStringSubmatch(name)
	total, err := strconv.ParseInt(r.Header.Get("X-ClipDock-Bytes"), 10, 64)
	if match == nil || err != nil || total < 1 || total > maxVideoBytes {
		return chunk{}, false
	}
	index, err := strconv.Atoi(r.PathValue("index"))
	if err != nil || index < 0 || index > int((total-1)/partBytes) {
		return chunk{}, false
	}
	offset := int64(index) * partBytes
	size := min(partBytes, total-offset)
	digest := r.Header.Get("X-ClipDock-SHA256")
	c := chunk{name, match[1] + "-" + match[2], digest, total, offset, size, index}
	return c, size == r.ContentLength && digestText.MatchString(digest)
}

// Never recreate a missing mount. A marker distinguishes different drives
// mounted under the same path, even across launches of the Mac app.
func selectVolume(path string) (*volume, error) {
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() {
		return nil, errOffline
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	if err = root.Mkdir(".clipdock", 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, err
	}
	if err = checkDir(root, ".clipdock"); err != nil {
		return nil, err
	}
	const marker = ".clipdock/library"
	id, err := root.ReadFile(marker)
	if errors.Is(err, os.ErrNotExist) {
		id = []byte(randomID())
		if err = writeExclusive(root, marker, id); err != nil {
			return nil, err
		}
	} else if err != nil || !digestText.Match(id) {
		return nil, errOffline
	}
	return &volume{path: path, id: string(id), info: info}, nil
}

func checkDir(root *os.Root, name string) error {
	info, err := root.Lstat(name)
	if err != nil || !info.IsDir() {
		return errOffline
	}
	return nil
}

func (v *volume) open() (*os.Root, error) {
	root, err := os.OpenRoot(v.path)
	if err != nil {
		return nil, errOffline
	}
	info, err := root.Stat(".")
	if err == nil && os.SameFile(info, v.info) && checkDir(root, ".clipdock") == nil {
		if marker, err := root.ReadFile(".clipdock/library"); err == nil && string(marker) == v.id {
			return root, nil
		}
	}
	root.Close()
	return nil, errOffline
}

func writeExclusive(root *os.Root, name string, data []byte) error {
	f, err := root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	return closeErr
}

func (m manifest) save(root *os.Root, name string) error {
	data, err := json.Marshal(m)
	if err != nil {
		return err
	}
	temp := name + "." + randomID()
	if err = writeExclusive(root, temp, data); err != nil {
		return err
	}
	if err = root.Rename(temp, name); err != nil {
		root.Remove(temp)
	}
	return err
}

func digestOf(f *os.File, offset, size int64) (string, error) {
	hash := sha256.New()
	if _, err := io.CopyN(hash, io.NewSectionReader(f, offset, size), size); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

// Serialize commits on the selected disk. Reordered requests, retries and
// process restarts all use the same offset and persisted per-part digests.
func (v *volume) receive(c chunk, body io.Reader) (complete, published bool, err error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	root, err := v.open()
	if err != nil {
		return false, false, err
	}
	defer root.Close()
	if err := root.Mkdir(c.month, 0755); err != nil && !errors.Is(err, os.ErrExist) {
		return false, false, err
	}
	if err := checkDir(root, c.month); err != nil {
		return false, false, err
	}
	final := c.month + "/" + c.name
	stage := ".clipdock/" + c.name + ".part"
	journal := stage + ".json"
	if info, err := root.Lstat(final); err == nil {
		if !info.Mode().IsRegular() || info.Size() != c.total {
			return false, false, errConflict
		}
		f, err := root.OpenFile(final, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
		if err != nil {
			return false, false, err
		}
		defer f.Close()
		sum, err := digestOf(f, c.offset, c.size)
		if err != nil || sum != c.digest {
			return false, false, errConflict
		}
		// Consume retries so clients can reuse a keep-alive connection.
		_, err = io.CopyN(io.Discard, body, c.size)
		return err == nil, false, err
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, false, err
	}

	m := manifest{c.total, make(map[int]string)}
	if raw, err := root.ReadFile(journal); err == nil {
		if json.Unmarshal(raw, &m) != nil || m.Bytes != c.total || m.Parts == nil {
			return false, false, errConflict
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, false, err
	}
	if old, ok := m.Parts[c.index]; ok && old != c.digest {
		return false, false, errConflict
	}
	f, err := root.OpenFile(stage, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return false, false, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > c.total {
		return false, false, errConflict
	}
	// A removed or truncated partial file invalidates its saved range receipts.
	for index := range m.Parts {
		if index < 0 || index > int((c.total-1)/partBytes) ||
			min(int64(index+1)*partBytes, c.total) > info.Size() {
			delete(m.Parts, index)
		}
	}
	if _, err := f.Seek(c.offset, io.SeekStart); err != nil {
		return false, false, err
	}
	hash := sha256.New()
	if _, err := io.CopyN(io.MultiWriter(f, hash), body, c.size); err != nil {
		return false, false, err
	}
	if hex.EncodeToString(hash.Sum(nil)) != c.digest {
		return false, false, errDigest
	}
	if err := f.Sync(); err != nil {
		return false, false, err
	}
	m.Parts[c.index] = c.digest
	if err := m.save(root, journal); err != nil {
		return false, false, err
	}
	count := int((c.total-1)/partBytes + 1)
	if len(m.Parts) != count {
		return false, false, nil
	}
	info, err = f.Stat()
	if err != nil || info.Size() != c.total {
		return false, false, errDigest
	}
	// Read the data back from the destination, including parts from earlier runs.
	for i := 0; i < count; i++ {
		offset := int64(i) * partBytes
		sum, err := digestOf(f, offset, min(partBytes, c.total-offset))
		if err != nil {
			return false, false, err
		}
		if sum != m.Parts[i] {
			delete(m.Parts, i)
			if err := m.save(root, journal); err != nil {
				return false, false, err
			}
			return false, false, errDigest
		}
	}
	if err := publish(root, stage, final); err != nil {
		return false, false, err
	}
	if err := root.Remove(journal); err != nil && !errors.Is(err, os.ErrNotExist) {
		return false, true, err
	}
	return true, true, nil
}
