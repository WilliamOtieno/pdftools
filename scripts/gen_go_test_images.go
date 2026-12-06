// Generates the PNG fixtures in tests/fixtures/images/go with Go's image/png.
// Run: cd tests/fixtures/images/go && go run ../../../../scripts/gen_go_test_images.go

package main

import (
	"image"
	"image/color"
	"image/color/palette"
	"image/png"
	"math"
	"os"
)

func save(name string, img image.Image, lvl png.CompressionLevel) {
	f, _ := os.Create(name)
	defer f.Close()
	enc := png.Encoder{CompressionLevel: lvl}
	enc.Encode(f, img)
}

func main() {
	w, h := 300, 100
	rgba := image.NewRGBA(image.Rect(0, 0, w, h))
	nrgba := image.NewNRGBA(image.Rect(0, 0, w, h))
	opaque := image.NewRGBA(image.Rect(0, 0, w, h))
	gray := image.NewGray(image.Rect(0, 0, w, h))
	gray16 := image.NewGray16(image.Rect(0, 0, w, h))
	rgba64 := image.NewRGBA64(image.Rect(0, 0, w, h))
	pal := image.NewPaletted(image.Rect(0, 0, w, h), append(color.Palette{color.RGBA{0, 0, 0, 0}}, palette.Plan9[:200]...))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			on := math.Abs(float64(y-50)-30*math.Sin(float64(x)/20)) < 3
			a := uint8(0)
			if on {
				a = 255
			} else if x > 250 {
				a = uint8(x)
			}
			c := color.NRGBA{uint8(x), uint8(y * 2), 120, a}
			rgba.Set(x, y, c)
			nrgba.Set(x, y, c)
			opaque.Set(x, y, color.RGBA{uint8(x), uint8(y * 2), 120, 255})
			gray.Set(x, y, color.Gray{uint8(x)})
			gray16.Set(x, y, color.Gray16{uint16(x * 200)})
			rgba64.Set(x, y, color.NRGBA64{uint16(x * 200), uint16(y * 600), 30000, uint16(a) * 257})
			if on {
				pal.Set(x, y, color.RGBA{0, 0, 128, 255})
			} else {
				pal.SetColorIndex(x, y, 0)
			}
		}
	}
	save("go_rgba.png", rgba, png.DefaultCompression)
	save("go_nrgba.png", nrgba, png.BestSpeed)
	save("go_opaque.png", opaque, png.BestCompression)
	save("go_gray.png", gray, png.DefaultCompression)
	save("go_gray16.png", gray16, png.DefaultCompression)
	save("go_rgba64.png", rgba64, png.DefaultCompression)
	save("go_paletted.png", pal, png.NoCompression)
}
