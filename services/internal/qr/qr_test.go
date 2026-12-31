package qr

import (
	"image"
	"image/color"
	"image/png"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// A reader that knows nothing about this package has to be able to read the codes.
const reader = `import Foundation
import Vision
for path in CommandLine.arguments.dropFirst() {
    let request = VNDetectBarcodesRequest()
    try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([request])
    print(request.results?.first?.payloadStringValue ?? "unreadable")
}`

func TestCodesCanBeRead(t *testing.T) {
	if _, err := exec.LookPath("swift"); err != nil || runtime.GOOS != "darwin" {
		t.Skip("needs the barcode reader of macOS")
	}
	dir := t.TempDir()
	var texts, files []string
	// One text for each version.
	for i, length := range []int{10, 20, 40, 60, 80, 100, 120, 150, 175, 210} {
		text := strings.Repeat("doomspeed://pair?key=aB3_-&x=%2F", 8)[:length]
		code, err := Encode(text)
		if err != nil {
			t.Fatal(err)
		}
		if want := (i+1)*4 + 17; len(code) != want {
			t.Errorf("%d bytes: size %d, not %d", length, len(code), want)
		}
		const scale = 8
		side := (len(code) + 8) * scale
		picture := image.NewGray(image.Rect(0, 0, side, side))
		for y := range side {
			for x := range side {
				cx, cy := x/scale-4, y/scale-4
				if !(cx >= 0 && cy >= 0 && cx < len(code) && cy < len(code) && code[cy][cx]) {
					picture.SetGray(x, y, color.Gray{Y: 255})
				}
			}
		}
		file := filepath.Join(dir, strings.Repeat("a", i+1)+".png")
		f, err := os.Create(file)
		if err != nil {
			t.Fatal(err)
		}
		if err := png.Encode(f, picture); err != nil {
			t.Fatal(err)
		}
		f.Close()
		texts, files = append(texts, text), append(files, file)
	}
	script := filepath.Join(dir, "read.swift")
	if err := os.WriteFile(script, []byte(reader), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command("swift", append([]string{script}, files...)...).CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	for i, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if line != texts[i] {
			t.Errorf("version %d: %q, not %q", i+1, line, texts[i])
		}
	}
	if _, err := Encode(strings.Repeat("x", 214)); err == nil {
		t.Error("a text that doesn't fit was accepted")
	}
}
