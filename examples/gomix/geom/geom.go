// Package geom is plain Go that Lisette code imports. Its API names a type
// of another Go package, units, so a consumer needs that typedef too.
package geom

import (
	"errors"
	"math"

	"example.com/gomix/units"
)

// Point is a point in the plane.
type Point struct {
	X, Y units.Meters
}

// Norm is the distance from the origin.
func (p Point) Norm() units.Meters {
	return units.Meters(math.Hypot(float64(p.X), float64(p.Y)))
}

// Parse makes a point from two numbers.
func Parse(xs []float64) (*Point, error) {
	if len(xs) != 2 {
		return nil, errors.New("want two numbers")
	}
	return &Point{units.Meters(xs[0]), units.Meters(xs[1])}, nil
}
