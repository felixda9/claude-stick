package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/draw"
	"image/jpeg"
	_ "image/png"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"time"
)

// picture is one capture of the whole desktop.
type picture struct {
	width, height int
	pixels        []byte             // as captured, to see quickly whether anything changed
	pointer       [3]int             // position and look of the mouse pointer, if it is not in the pixels
	image         func() *image.RGBA // the finished picture, made only when it is needed
}

func (p picture) same(q picture) bool {
	return p.width == q.width && p.pointer == q.pointer && bytes.Equal(p.pixels, q.pixels)
}

// screen is one way of taking pictures. Each system file has an openScreen that picks the right one.
type screen interface {
	grab() (picture, error)
	count() int
	pace() time.Duration // between two pictures of a live view, or 0 if it cannot be done decently
}

// camera takes one picture at a time. After a failure it looks again for a way that works.
type camera struct {
	mu     sync.Mutex
	screen screen
}

func (c *camera) grab() (picture, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.screen == nil {
		s, err := openScreen()
		if err != nil {
			return picture{}, err
		}
		c.screen = s
	}
	p, err := c.screen.grab()
	if err != nil {
		c.screen = nil
	}
	return p, err
}

func (c *camera) count() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.screen == nil {
		return 0
	}
	return c.screen.count()
}

func (c *camera) pace() time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.screen == nil {
		return 0
	}
	return c.screen.pace()
}

func (h *helper) screenshot(r request) (msg, error) {
	p, err := h.camera.grab()
	if err != nil {
		return nil, err
	}
	b, w, hh, err := p.jpeg(r.MaxWidth, r.Quality)
	if err != nil {
		return nil, err
	}
	if _, err := h.sendAll(r.ID, "data", bytes.NewReader(b)); err != nil {
		return nil, err
	}
	return msg{"width": w, "height": hh, "screen": []int{0, 0, p.width, p.height}}, nil
}

// stream serves one live view connection. The viewer asks for each picture, so a slow link gets fewer.
func (h *helper) stream(conn net.Conn) {
	defer conn.Close()
	say("Someone is watching this screen", "")
	defer say("Someone stopped watching this screen", "")
	in := bufio.NewReader(conn)
	pace := h.camera.pace()
	if pace == 0 {
		pace = time.Second // the screen went away since the viewer connected; the first grab tells why
	}
	tick := time.NewTicker(pace)
	defer tick.Stop()
	var last picture
	for {
		line, err := in.ReadBytes('\n')
		if err != nil {
			return
		}
		var ask struct{ W, Q int }
		if json.Unmarshal(line, &ask) != nil {
			return
		}
		b, w, hh, err := h.nextPicture(&last, tick, ask.W, ask.Q)
		answer := msg{"size": len(b)}
		if err != nil {
			answer["error"] = err.Error()
		} else if len(b) > 0 {
			answer["w"], answer["h"] = w, hh
		}
		if writeLine(conn, answer) != nil {
			return
		}
		if _, err := conn.Write(b); err != nil {
			return
		}
	}
}

// nextPicture waits until the screen differs from last. After two seconds without a change it returns nothing.
func (h *helper) nextPicture(last *picture, tick *time.Ticker, maxWidth, quality int) ([]byte, int, int, error) {
	for end := time.Now().Add(2 * time.Second); time.Now().Before(end); {
		<-tick.C
		p, err := h.camera.grab()
		if err != nil {
			return nil, 0, 0, err
		}
		if !p.same(*last) {
			*last = p
			return p.jpeg(maxWidth, quality)
		}
	}
	return nil, 0, 0, nil
}

func (p picture) jpeg(maxWidth, quality int) ([]byte, int, int, error) {
	img, w, h := p.image(), p.width, p.height
	if maxWidth > 0 && w > maxWidth {
		w, h = maxWidth, max(1, h*maxWidth/w)
		img = shrink(img, w, h)
	}
	var b bytes.Buffer
	err := jpeg.Encode(&b, img, &jpeg.Options{Quality: quality})
	return b.Bytes(), w, h, err
}

// shrink makes each new pixel the average of the area it covers, which keeps small text readable.
func shrink(src *image.RGBA, w, h int) *image.RGBA {
	dst := image.NewRGBA(image.Rect(0, 0, w, h))
	columns, rows := overlaps(src.Rect.Dx(), w), overlaps(src.Rect.Dy(), h)
	parallel(h, func(y, end int) {
		sums := make([]float32, w*3)
		for ; y < end; y++ {
			clear(sums)
			for _, row := range rows[y] {
				line := src.Pix[row.from*src.Stride:]
				for x, column := range columns {
					var r, g, b float32
					for _, c := range column {
						p := line[c.from*4 : c.from*4+3]
						r += float32(p[0]) * c.share
						g += float32(p[1]) * c.share
						b += float32(p[2]) * c.share
					}
					s := sums[x*3 : x*3+3]
					s[0] += r * row.share
					s[1] += g * row.share
					s[2] += b * row.share
				}
			}
			out := dst.Pix[y*dst.Stride:]
			for x := range w {
				out[x*4], out[x*4+1], out[x*4+2], out[x*4+3] = uint8(sums[x*3]+.5), uint8(sums[x*3+1]+.5), uint8(sums[x*3+2]+.5), 255
			}
		}
	})
	return dst
}

type overlap struct {
	from  int
	share float32 // how much of the new pixel this old one covers
}

// overlaps lists for each of m new pixels which of the n old ones lie under it, for m <= n.
func overlaps(n, m int) [][]overlap {
	lists := make([][]overlap, m)
	for to := range lists {
		start, end := to*n, (to+1)*n // the new pixel, in units of 1/m old pixels
		for from := start / m; from*m < end; from++ {
			covered := min(end, (from+1)*m) - max(start, from*m)
			lists[to] = append(lists[to], overlap{from, float32(covered) / float32(n)})
		}
	}
	return lists
}

// parallel gives every processor core an equal share of a picture's lines.
func parallel(lines int, do func(from, to int)) {
	cores := runtime.GOMAXPROCS(0)
	var busy sync.WaitGroup
	for i := range cores {
		busy.Go(func() { do(lines*i/cores, lines*(i+1)/cores) })
	}
	busy.Wait()
}

var scratch struct {
	once sync.Once
	dir  string
	err  error
}

// tool runs a program that saves a picture of the screen to a file, which exists only for a moment.
func tool(ending string, command ...string) (picture, error) {
	files, err := toolFiles(1, ending, command...)
	if err != nil {
		return picture{}, err
	}
	defer os.Remove(files[0])
	f, err := os.Open(files[0])
	if err != nil {
		return picture{}, err
	}
	defer f.Close()
	decoded, _, err := image.Decode(bufio.NewReader(f))
	if err != nil {
		return picture{}, err
	}
	size := decoded.Bounds().Size()
	img := image.NewRGBA(image.Rectangle{Max: size})
	draw.Draw(img, img.Rect, decoded, decoded.Bounds().Min, draw.Src)
	return picture{width: size.X, height: size.Y, pixels: img.Pix, image: func() *image.RGBA { return img }}, nil
}

// toolFiles adds up to n file names to a command and returns the files it made.
func toolFiles(n int, ending string, command ...string) ([]string, error) {
	scratch.once.Do(func() { scratch.dir, scratch.err = os.MkdirTemp("", "claude-stick-") })
	if scratch.err != nil {
		return nil, scratch.err
	}
	var names []string
	for i := range n {
		names = append(names, filepath.Join(scratch.dir, fmt.Sprintf("screen%d%s", i, ending)))
	}
	limit, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(limit, command[0], append(command[1:], names...)...)
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("%s: %w", command[0], err)
	}
	var made []string
	for _, name := range names {
		if _, err := os.Stat(name); err == nil {
			made = append(made, name)
		}
	}
	if made == nil {
		return nil, errors.New(command[0] + " made no picture")
	}
	return made, nil
}

func (c *camera) cleanUp() {
	if scratch.dir != "" {
		os.RemoveAll(scratch.dir)
	}
}
