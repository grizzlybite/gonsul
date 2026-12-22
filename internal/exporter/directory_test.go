package exporter

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

type directoryTestConfig struct {
	expanderTestConfig
	root       string
	expandYAML bool
}

func (c directoryTestConfig) GetRepoRootDir() string       { return c.root }
func (c directoryTestConfig) ShouldExpandYAML() bool       { return c.expandYAML }
func (c directoryTestConfig) GetValidExtensions() []string { return []string{"yaml", "yml"} }

func TestParseDirSkipsBlankYAMLFiles(t *testing.T) {
	const service = "enabled: true\n"
	for _, tt := range []struct {
		name       string
		expandYAML bool
		want       map[string]string
	}{
		{"expanded", true, map[string]string{"service/enabled": "true"}},
		{"raw", false, map[string]string{"service": service}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			root := t.TempDir()
			requireNoError(t, os.WriteFile(filepath.Join(root, "empty.yaml"), nil, 0600))
			requireNoError(t, os.WriteFile(filepath.Join(root, "placeholder.yml"), []byte(" \t\r\n\n"), 0600))
			requireNoError(t, os.WriteFile(filepath.Join(root, "service.yaml"), []byte(service), 0600))

			exp := &exporter{config: directoryTestConfig{root: root, expandYAML: tt.expandYAML}}
			localData := map[string]string{}
			requireNoError(t, exp.parseDir(root, localData))
			if !reflect.DeepEqual(localData, tt.want) {
				t.Fatalf("parsed entries = %v, want %v", localData, tt.want)
			}
		})
	}
}

func TestParseFileRejectsExplicitYAMLNullRoot(t *testing.T) {
	exp := &exporter{config: expanderTestConfig{}}
	assertValidationError(t, func() error {
		return exp.parseFile("config.yaml", "null\n", map[string]string{})
	}, "root document must be an object")
}
