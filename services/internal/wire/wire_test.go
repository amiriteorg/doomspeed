package wire

import (
	"encoding/json"
	"os"
	"reflect"
	"regexp"
	"testing"
)

// The app reads the same file. What one side changes alone breaks here or there.
func TestTheContract(t *testing.T) {
	data, err := os.ReadFile("../../../protocol/events.json")
	if err != nil {
		t.Fatal(err)
	}
	var plain []map[string]any
	var events []Event
	if err := json.Unmarshal(data, &plain); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &events); err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for i, e := range events {
		seen[e.Kind] = true
		again, _ := json.Marshal(e)
		var back map[string]any
		_ = json.Unmarshal(again, &back)
		if !reflect.DeepEqual(back, plain[i]) {
			t.Errorf("%v became %v", plain[i], back)
		}
	}
	source, err := os.ReadFile("wire.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range regexp.MustCompile(`(?m)^\t[A-Z]\w+ +(?:Kind )?= "(\w+)"`).FindAllStringSubmatch(string(source), -1) {
		if kind := m[1]; !seen[kind] && kind != AccessAsk && kind != AccessEdits && kind != AccessFull {
			t.Errorf("events.json has no %q", kind)
		}
	}
	if len(seen) < 20 {
		t.Errorf("only %d kinds", len(seen))
	}
}

func TestTheVaultsContract(t *testing.T) {
	data, err := os.ReadFile("../../../protocol/vault.json")
	if err != nil {
		t.Fatal(err)
	}
	var vault Vault
	var plain, back any
	if err := json.Unmarshal(data, &vault); err != nil {
		t.Fatal(err)
	}
	_ = json.Unmarshal(data, &plain)
	again, _ := json.Marshal(vault)
	_ = json.Unmarshal(again, &back)
	if !reflect.DeepEqual(plain, back) {
		t.Errorf("%v became %v", plain, back)
	}
}
