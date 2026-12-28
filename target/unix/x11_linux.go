package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/draw"
	"io"
	"math/bits"
	"strings"
	"time"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/randr"
	"github.com/jezek/xgb/xfixes"
	"github.com/jezek/xgb/xinerama"
	"github.com/jezek/xgb/xproto"
)

// x11 reads the screen straight from the X server.
type x11 struct {
	conn             *xgb.Conn
	root             xproto.Drawable
	pixelSize        int // bytes
	red, green, blue channel
	pointer          bool
}

// channel turns one colour of a pixel into 0 to 255, for screens with 16, 24 or 30 bit colour.
type channel struct {
	mask  uint32
	shift int
	value []uint8
}

func newChannel(mask uint32) channel {
	c := channel{mask: mask, shift: bits.TrailingZeros32(mask), value: make([]uint8, 1<<bits.OnesCount32(mask))}
	for i := range c.value {
		c.value[i] = uint8(i * 255 / (len(c.value) - 1))
	}
	return c
}

func (c *channel) of(pixel uint32) uint8 { return c.value[pixel&c.mask>>c.shift] }

func openX11() (*x11, error) {
	xgb.Logger.SetOutput(io.Discard) // it would write into the terminal
	conn, err := xgb.NewConn()
	if err != nil {
		return nil, err
	}
	setup := xproto.Setup(conn)
	s := setup.DefaultScreen(conn)
	x := &x11{conn: conn, root: xproto.Drawable(s.Root)}
	for _, f := range setup.PixmapFormats {
		if f.Depth == s.RootDepth {
			x.pixelSize = int(f.BitsPerPixel) / 8
		}
	}
	trueColour := false
	for _, d := range s.AllowedDepths {
		for _, v := range d.Visuals {
			if v.VisualId == s.RootVisual && v.Class == xproto.VisualClassTrueColor {
				x.red, x.green, x.blue = newChannel(v.RedMask), newChannel(v.GreenMask), newChannel(v.BlueMask)
				trueColour = true
			}
		}
	}
	if !trueColour || x.pixelSize != 2 && x.pixelSize != 4 || setup.ImageByteOrder != xproto.ImageOrderLSBFirst {
		conn.Close()
		return nil, errors.New("unusual screen format")
	}
	if xfixes.Init(conn) == nil {
		_, err := xfixes.QueryVersion(conn, 4, 0).Reply() // the server wants this before any other request
		x.pointer = err == nil
	}
	go func() { // events are not used, but would pile up
		for {
			if event, err := conn.WaitForEvent(); event == nil && err == nil {
				return
			}
		}
	}()
	return x, nil
}

func (x *x11) grab() (picture, error) {
	p, err := x.capture()
	if err != nil {
		x.conn.Close()
		err = fmt.Errorf("the X server gave no picture of the screen: %w", err)
	}
	return p, err
}

func (x *x11) capture() (picture, error) {
	size, err := xproto.GetGeometry(x.conn, x.root).Reply()
	if err != nil {
		return picture{}, err
	}
	const allPlanes = 1<<32 - 1
	raw, err := xproto.GetImage(x.conn, xproto.ImageFormatZPixmap, x.root, 0, 0, size.Width, size.Height, allPlanes).Reply()
	if err != nil {
		return picture{}, err
	}
	p := picture{width: int(size.Width), height: int(size.Height), pixels: raw.Data}
	if len(p.pixels) < p.width*p.height*x.pixelSize {
		return picture{}, errors.New("the X server sent an incomplete picture")
	}
	var cursor *xfixes.GetCursorImageReply
	if x.pointer {
		if cursor, err = xfixes.GetCursorImage(x.conn).Reply(); err == nil {
			p.pointer = [3]int{int(cursor.X), int(cursor.Y), int(cursor.CursorSerial)}
		}
	}
	p.image = func() *image.RGBA {
		img := x.decode(p)
		if cursor != nil {
			drawPointer(img, cursor)
		}
		return img
	}
	return p, nil
}

func (x *x11) decode(p picture) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, p.width, p.height))
	stride := len(p.pixels) / p.height
	parallel(p.height, func(y, end int) {
		for ; y < end; y++ {
			in, out := p.pixels[y*stride:], img.Pix[y*img.Stride:(y+1)*img.Stride]
			for len(out) > 0 {
				pixel := uint32(binary.LittleEndian.Uint16(in))
				if x.pixelSize == 4 {
					pixel = binary.LittleEndian.Uint32(in)
				}
				out[0], out[1], out[2], out[3] = x.red.of(pixel), x.green.of(pixel), x.blue.of(pixel), 255
				in, out = in[x.pixelSize:], out[4:]
			}
		}
	})
	return img
}

func drawPointer(img *image.RGBA, c *xfixes.GetCursorImageReply) {
	w, h := int(c.Width), int(c.Height)
	pointer := image.NewRGBA(image.Rect(0, 0, w, h))
	for i, argb := range c.CursorImage[:min(len(c.CursorImage), w*h)] {
		binary.BigEndian.PutUint32(pointer.Pix[i*4:], argb<<8|argb>>24)
	}
	corner := image.Pt(int(c.X)-int(c.Xhot), int(c.Y)-int(c.Yhot))
	draw.Draw(img, pointer.Rect.Add(corner), pointer, image.Point{}, draw.Over)
}

// onWayland tells whether this X server only serves old programs on a Wayland desktop. Its own picture is black.
func (x *x11) onWayland() bool {
	if randr.Init(x.conn) != nil {
		return false
	}
	r, err := randr.GetScreenResourcesCurrent(x.conn, xproto.Window(x.root)).Reply()
	if err != nil || len(r.Outputs) == 0 {
		return false
	}
	out, err := randr.GetOutputInfo(x.conn, r.Outputs[0], r.ConfigTimestamp).Reply()
	return err == nil && strings.HasPrefix(string(out.Name), "XWAYLAND")
}

func (x *x11) count() int {
	if xinerama.Init(x.conn) == nil {
		if r, err := xinerama.QueryScreens(x.conn).Reply(); err == nil && r.Number > 0 {
			return int(r.Number)
		}
	}
	return 1
}

func (x *x11) pace() time.Duration { return 75 * time.Millisecond }
