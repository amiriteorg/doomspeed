// Package qr draws QR codes in a terminal: byte mode, medium error correction, up to 213 bytes (version 10).
package qr

import (
	"errors"
	"strings"
)

// For versions 1 to 10 at level M: error correction bytes per block, and the data bytes of each block.
var versions = [][]int{
	{10, 16}, {16, 28}, {26, 44}, {18, 32, 32}, {24, 43, 43}, {16, 27, 27, 27, 27}, {18, 31, 31, 31, 31},
	{22, 38, 38, 39, 39}, {22, 36, 36, 36, 37, 37}, {26, 43, 43, 43, 43, 44},
}

var alignments = [][]int{{}, {6, 18}, {6, 22}, {6, 26}, {6, 30}, {6, 34}, {6, 22, 38}, {6, 24, 42}, {6, 26, 46}, {6, 28, 50}}

// Code is a finished code. True is dark.
type Code [][]bool

type grid struct {
	size  int
	dark  [][]bool
	fixed [][]bool
}

func Encode(text string) (Code, error) {
	for i, blocks := range versions {
		version, capacity := i+1, 0
		for _, n := range blocks[1:] {
			capacity += n
		}
		header := 12 // bits: mode and length
		if version == 10 {
			header = 20
		}
		if header+8*len(text) <= 8*capacity {
			return draw(version, codewords(text, version, capacity, blocks)), nil
		}
	}
	return nil, errors.New("the text is too long for a code")
}

func codewords(text string, version, capacity int, blocks []int) []byte {
	var bits []bool
	put := func(value, count int) {
		for i := count - 1; i >= 0; i-- {
			bits = append(bits, value>>i&1 == 1)
		}
	}
	put(4, 4)
	if version == 10 {
		put(len(text), 16)
	} else {
		put(len(text), 8)
	}
	for _, b := range []byte(text) {
		put(int(b), 8)
	}
	for i := 0; i < 4 && len(bits) < 8*capacity; i++ {
		bits = append(bits, false)
	}
	for len(bits)%8 != 0 {
		bits = append(bits, false)
	}
	data := make([]byte, len(bits)/8, capacity)
	for i, b := range bits {
		if b {
			data[i/8] |= 0x80 >> (i % 8)
		}
	}
	for pad := byte(0xEC); len(data) < capacity; pad ^= 0xEC ^ 0x11 {
		data = append(data, pad)
	}
	// The blocks are interleaved, so that a scratch damages a little of each.
	var parts, corrections [][]byte
	longest := 0
	for _, n := range blocks[1:] {
		parts = append(parts, data[:n])
		corrections = append(corrections, correction(data[:n], blocks[0]))
		data = data[n:]
		longest = max(longest, n)
	}
	var out []byte
	for i := range longest {
		for _, p := range parts {
			if i < len(p) {
				out = append(out, p[i])
			}
		}
	}
	for i := range blocks[0] {
		for _, c := range corrections {
			out = append(out, c[i])
		}
	}
	return out
}

func multiply(a, b byte) byte {
	product := 0
	for i := 7; i >= 0; i-- {
		product = product<<1 ^ (product>>7)*0x11D
		product ^= int(b>>i&1) * int(a)
	}
	return byte(product)
}

// correction is the remainder of a Reed-Solomon division.
func correction(data []byte, count int) []byte {
	divisor := make([]byte, count)
	divisor[count-1] = 1
	root := byte(1)
	for range count {
		for j := range divisor {
			divisor[j] = multiply(divisor[j], root)
			if j+1 < count {
				divisor[j] ^= divisor[j+1]
			}
		}
		root = multiply(root, 2)
	}
	rest := make([]byte, count)
	for _, b := range data {
		factor := b ^ rest[0]
		copy(rest, rest[1:])
		rest[count-1] = 0
		for j := range rest {
			rest[j] ^= multiply(divisor[j], factor)
		}
	}
	return rest
}

func draw(version int, data []byte) Code {
	g := &grid{size: version*4 + 17}
	for range g.size {
		g.dark, g.fixed = append(g.dark, make([]bool, g.size)), append(g.fixed, make([]bool, g.size))
	}
	for i := range g.size {
		g.set(6, i, i%2 == 0)
		g.set(i, 6, i%2 == 0)
	}
	for _, corner := range [][2]int{{3, 3}, {g.size - 4, 3}, {3, g.size - 4}} {
		for dy := -4; dy <= 4; dy++ {
			for dx := -4; dx <= 4; dx++ {
				x, y, ring := corner[0]+dx, corner[1]+dy, max(abs(dx), abs(dy))
				if x >= 0 && x < g.size && y >= 0 && y < g.size {
					g.set(x, y, ring != 2 && ring != 4)
				}
			}
		}
	}
	centers := alignments[version-1]
	for i, x := range centers {
		for j, y := range centers {
			last := len(centers) - 1
			if (i == 0 && j == 0) || (i == 0 && j == last) || (i == last && j == 0) {
				continue
			}
			for dy := -2; dy <= 2; dy++ {
				for dx := -2; dx <= 2; dx++ {
					g.set(x+dx, y+dy, max(abs(dx), abs(dy)) != 1)
				}
			}
		}
	}
	g.format(0)
	if version >= 7 {
		rest := version
		for range 12 {
			rest = rest<<1 ^ (rest>>11)*0x1F25
		}
		bits := version<<12 | rest
		for i := range 18 {
			a, b := g.size-11+i%3, i/3
			g.set(a, b, bits>>i&1 == 1)
			g.set(b, a, bits>>i&1 == 1)
		}
	}
	// The data goes up and down in columns of two, from the right.
	i := 0
	for right := g.size - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		for v := range g.size {
			y := v
			if (right+1)&2 == 0 {
				y = g.size - 1 - v
			}
			for _, x := range []int{right, right - 1} {
				if !g.fixed[y][x] && i < len(data)*8 {
					g.dark[y][x] = data[i/8]>>(7-i%8)&1 == 1
					i++
				}
			}
		}
	}
	best, lowest := 0, 1<<30
	for mask := range 8 {
		g.format(mask)
		g.mask(mask)
		if p := g.penalty(); p < lowest {
			best, lowest = mask, p
		}
		g.mask(mask)
	}
	g.format(best)
	g.mask(best)
	return g.dark
}

func abs(n int) int { return max(n, -n) }

func (g *grid) set(x, y int, dark bool) { g.dark[y][x], g.fixed[y][x] = dark, true }

func (g *grid) format(mask int) {
	rest := mask // level M is 00
	for range 10 {
		rest = rest<<1 ^ (rest>>9)*0x537
	}
	bits := (mask<<10 | rest) ^ 0x5412
	bit := func(i int) bool { return bits>>i&1 == 1 }
	for i := range 6 {
		g.set(8, i, bit(i))
	}
	g.set(8, 7, bit(6))
	g.set(8, 8, bit(7))
	g.set(7, 8, bit(8))
	for i := 9; i < 15; i++ {
		g.set(14-i, 8, bit(i))
	}
	for i := range 8 {
		g.set(g.size-1-i, 8, bit(i))
	}
	for i := 8; i < 15; i++ {
		g.set(8, g.size-15+i, bit(i))
	}
	g.set(8, g.size-8, true)
}

func (g *grid) mask(mask int) {
	for y := range g.size {
		for x := range g.size {
			var flip bool
			switch mask {
			case 0:
				flip = (x+y)%2 == 0
			case 1:
				flip = y%2 == 0
			case 2:
				flip = x%3 == 0
			case 3:
				flip = (x+y)%3 == 0
			case 4:
				flip = (x/3+y/2)%2 == 0
			case 5:
				flip = x*y%2+x*y%3 == 0
			case 6:
				flip = (x*y%2+x*y%3)%2 == 0
			case 7:
				flip = ((x+y)%2+x*y%3)%2 == 0
			}
			if flip && !g.fixed[y][x] {
				g.dark[y][x] = !g.dark[y][x]
			}
		}
	}
}

// penalty is how hard the code is to read: long runs, solid squares, shapes like the corners, and too much of one colour.
func (g *grid) penalty() int {
	total, dark := 0, 0
	at := func(x, y int, flipped bool) bool {
		if flipped {
			x, y = y, x
		}
		return g.dark[y][x]
	}
	for _, flipped := range []bool{false, true} {
		for y := range g.size {
			run, line := 0, 0
			for x := range g.size {
				d := at(x, y, flipped)
				if x > 0 && d == at(x-1, y, flipped) {
					run++
				} else {
					run = 1
				}
				if run == 5 {
					total += 3
				} else if run > 5 {
					total++
				}
				line = line << 1 & 0x7FF
				if d {
					line |= 1
				}
				if x >= 10 && (line == 0x5D || line == 0x5D0) {
					total += 40
				}
			}
		}
	}
	for y := range g.size {
		for x := range g.size {
			if g.dark[y][x] {
				dark++
			}
			if x > 0 && y > 0 && g.dark[y][x] == g.dark[y][x-1] && g.dark[y][x] == g.dark[y-1][x] && g.dark[y][x] == g.dark[y-1][x-1] {
				total += 3
			}
		}
	}
	return total + abs(dark*20-g.size*g.size*10)/(g.size*g.size)*10
}

// String draws two rows per line of text, black on white whatever the terminal's colours are.
func (c Code) String() string {
	const quiet = 2
	at := func(x, y int) bool {
		return y >= 0 && y < len(c) && x >= 0 && x < len(c) && c[y][x]
	}
	var out strings.Builder
	for y := -quiet; y < len(c)+quiet; y += 2 {
		out.WriteString("\x1b[30;107m")
		for x := -quiet; x < len(c)+quiet; x++ {
			switch top, bottom := at(x, y), at(x, y+1); {
			case top && bottom:
				out.WriteString("█")
			case top:
				out.WriteString("▀")
			case bottom:
				out.WriteString("▄")
			default:
				out.WriteString(" ")
			}
		}
		out.WriteString("\x1b[0m\n")
	}
	return out.String()
}
