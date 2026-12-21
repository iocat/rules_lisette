// Package units is plain Go: a length type for the packages above it.
package units

// Meters is a length.
type Meters float64

// Double is twice the length.
func (m Meters) Double() Meters { return m * 2 }
