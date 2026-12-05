package main

import (
	"fmt"
	"regexp"
)

var localRE = regexp.MustCompile(`^local:[a-z0-9][a-z0-9.+-]*$`)

var ppaRE = regexp.MustCompile(`^ppa:[a-z0-9][a-z0-9+.-]*/[a-z0-9][a-z0-9+.-]*$`)

func validateBinaries(v string) (string, error) {
	switch {
	case v == "" || v == "archive" || v == "salsa":
		return v, nil
	case ppaRE.MatchString(v):
		return v, nil
	case v == "local" || localRE.MatchString(v):
		return v, nil
	}
	return "", fmt.Errorf("binaries=%q is not valid. Accepted values: \"\" (no binary checks), \"ppa:owner/name\", \"archive\", \"salsa\", \"local\", \"local:<dist>\"", v)
}
