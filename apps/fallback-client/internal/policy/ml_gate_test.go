package policy

import (
	"math"
	"path/filepath"
	"testing"
)

func TestMLModelParityWithPythonArtifact(t *testing.T) {
	modelPath := filepath.Join("..", "..", "..", "..", "ml", "step14", "model-weights.json")
	m, err := LoadMLModel(modelPath)
	if err != nil {
		t.Fatalf("LoadMLModel failed: %v", err)
	}
	if m.SchemaVersion != "step14-logreg-v2-no-age" {
		t.Fatalf("unexpected schema_version %q", m.SchemaVersion)
	}

	cases := []struct {
		name string
		x    [7]float64
		want float64
	}{
		{"healthy-3600s-streak1", [7]float64{1, 4.7, 0.9953, 3600, 1, 0.0, 0}, 0.9096},
		{"healthy-3600s-streak50", [7]float64{1, 4.7, 0.9953, 3600, 50, 0.0, 0}, 0.9916},
		{"fullb-fail-1", [7]float64{1, 4.7, 0.9953, 180, 50, 0.0, 0}, 0.9916},
		{"fullb-fail-2", [7]float64{1, 4.7, 0.9953, 180, 50, 0.35, 1}, 0.9195},
		{"fullb-fail-3", [7]float64{1, 4.7, 0.9953, 180, 50, 0.5775, 2}, 0.6799},
		{"fullb-fail-4", [7]float64{1, 4.7, 0.9953, 180, 50, 0.725375, 3}, 0.3767},
		{"fullb-fail-5", [7]float64{1, 4.7, 0.9953, 180, 50, 0.82149375, 4}, 0.1848},
	}

	for _, tc := range cases {
		prob, _ := m.Predict(tc.x)
		if math.Abs(prob-tc.want) > 0.0005 {
			t.Errorf("%s: got prob=%.6f want≈%.4f", tc.name, prob, tc.want)
		}
	}
}
