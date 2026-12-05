package main

import (
	"context"
	"fmt"
	"strings"

	"github.com/talhaHavadar/interstellar/pkg/wormhole"
)

type buildBinaryInput struct {
	Source       string `json:"source" jsonschema:"local path to the source tree on the builder, OR a git URL (https://, ssh://, git@host:…) with an optional @<branch-or-tag>; git URLs are cloned into a fresh temp workspace"`
	Distribution string `json:"distribution" jsonschema:"target distribution for sbuild -d (e.g. unstable, trixie, experimental)"`
	Arch         string `json:"arch,omitempty" jsonschema:"target architecture; the builder's native arch if empty"`
	Depth        int    `json:"depth,omitempty" jsonschema:"git clone depth for a git source (0 = full history; needed for gbp/pristine-tar)"`
}

type buildSourceInput struct {
	Source string `json:"source" jsonschema:"local path to the source tree on the builder, OR a git URL with an optional @<branch-or-tag>; git URLs are cloned into a fresh temp workspace"`
	Depth  int    `json:"depth,omitempty" jsonschema:"git clone depth for a git source (0 = full history; needed for gbp/pristine-tar)"`
}

type lintInput struct {
	Source   string `json:"source" jsonschema:"local path to the source tree on the builder, OR a git URL with an optional @<branch-or-tag>; used to build-and-lint, or (with binaries) to read the package name, version and series of the binaries to fetch"`
	Depth    int    `json:"depth,omitempty" jsonschema:"git clone depth for a git source (0 = full history)"`
	Binaries string `json:"binaries,omitempty" jsonschema:"optional prebuilt binaries to lint instead of building locally: ppa:owner/name (Launchpad PPA, also lints its source files), archive (the Debian archive), salsa (the Salsa CI build of the checked-out commit), or local or local:<dist> (builds the binaries with sbuild on the builder, which adds the full build time). Empty builds the source package locally and lints it. Name and version come from debian/changelog"`
}

type checkWatchInput struct {
	Source string `json:"source" jsonschema:"local path to the source tree (with debian/watch) on the builder, OR a git URL with an optional @<branch-or-tag>; git URLs are cloned into a fresh temp workspace"`
	Depth  int    `json:"depth,omitempty" jsonschema:"git clone depth for a git source (0 = full history)"`
}

type buildResult struct {
	Success       bool            `json:"success"`
	ExitCode      int             `json:"exit_code"`
	Changes       string          `json:"changes,omitempty"`
	Artifacts     []string        `json:"artifacts"`
	Lintian       *lintianSummary `json:"lintian,omitempty"`
	BuildWarnings *reviewStep     `json:"build_warnings,omitempty"`
	Workspace     string          `json:"workspace,omitempty"` // git builds: the temp clone dir (removed on success, kept on failure)
	LogTail       string          `json:"log_tail,omitempty"`
}

func buildBinaryPackage(ctx context.Context, call *wormhole.Call, in buildBinaryInput) (any, error) {
	if in.Source == "" {
		return nil, fmt.Errorf("source is required")
	}
	if in.Distribution == "" {
		return nil, fmt.Errorf("distribution is required")
	}
	r, err := runnerFor(call, "builder")
	if err != nil {
		return nil, err
	}
	defer r.Close()

	toolArgs := []string{in.Distribution}
	if in.Arch != "" {
		toolArgs = append(toolArgs, in.Arch)
	}
	call.Logf("info", "building binary package from %s", in.Source)
	call.Progress(-1, "running sbuild")
	stop := startHeartbeat(call, "sbuild", heartbeatInterval)
	res, err := r.Run(ctx, pipelineCommand(buildBinaryBody, in.Source, in.Depth, toolArgs...))
	stop()
	if err != nil {
		return nil, err
	}
	out := combine(res)
	if err := relayError(out); err != nil {
		return nil, err
	}
	for _, w := range warningMarkers(out) {
		call.Logf("warn", "%s", w)
	}
	return finishBuildResult(call, res.ExitCode, out), nil
}

// finishBuildResult assembles the buildResult both build tools share from
// their combined output: artifacts (plus the .changes pick), the
// build_warnings step, and a log tail that keeps more lines for failures —
// a failed build's console tail is the only diagnostics that crossed the
// wire, since the scripts cap their own output.
func finishBuildResult(call *wormhole.Call, exitCode int, out string) buildResult {
	buildWarnings := findReviewStep(parseReviewSteps(out), "build_warnings")
	if buildWarnings != nil && buildWarnings.Status == "warn" {
		call.Logf("warn", "%s", buildWarnings.Summary)
	}
	artifacts := findArtifacts(out)
	tailLines := 60
	if exitCode != 0 {
		tailLines = 200
	}
	return buildResult{
		Success:       exitCode == 0,
		ExitCode:      exitCode,
		Changes:       pickExt(artifacts, ".changes"),
		Artifacts:     artifacts,
		Lintian:       parseLintian(out),
		BuildWarnings: buildWarnings,
		Workspace:     parseWorkspace(out),
		LogTail:       tail(cutBuildWarningsBlock(out), tailLines),
	}
}

func buildSourcePackage(ctx context.Context, call *wormhole.Call, in buildSourceInput) (any, error) {
	if in.Source == "" {
		return nil, fmt.Errorf("source is required")
	}
	r, err := runnerFor(call, "builder")
	if err != nil {
		return nil, err
	}
	defer r.Close()

	call.Logf("info", "building source package from %s", in.Source)
	call.Progress(-1, "running dpkg-buildpackage -S")
	stop := startHeartbeat(call, "source build", heartbeatInterval)
	res, err := r.Run(ctx, pipelineCommand(buildSourceBody, in.Source, in.Depth))
	stop()
	if err != nil {
		return nil, err
	}
	out := combine(res)
	if err := relayError(out); err != nil {
		return nil, err
	}
	for _, w := range warningMarkers(out) {
		call.Logf("warn", "%s", w)
	}
	return finishBuildResult(call, res.ExitCode, out), nil
}

type lintResult struct {
	Mode     string          `json:"mode"` // "source" (built locally), "ppa" (from Launchpad), "archive" (from the Debian archive) or "salsa" (from Salsa CI) or "local" (built with sbuild)
	ExitCode int             `json:"exit_code"`
	Summary  *lintianSummary `json:"summary,omitempty"`
	Warnings []string        `json:"warnings,omitempty"`
	LogTail  string          `json:"log_tail,omitempty"`
}

func lint(ctx context.Context, call *wormhole.Call, in lintInput) (any, error) {
	if in.Source == "" {
		return nil, fmt.Errorf("source is required")
	}
	if _, err := validateBinaries(in.Binaries); err != nil {
		return nil, err
	}
	r, err := runnerFor(call, "builder")
	if err != nil {
		return nil, err
	}
	defer r.Close()

	mode := "source"
	var toolArgs []string
	if in.Binaries != "" {
		mode = in.Binaries
		if strings.HasPrefix(mode, "ppa:") {
			mode = "ppa"
		} else if strings.HasPrefix(mode, "local") {
			mode = "local"
		}
		toolArgs = append(toolArgs, in.Binaries)
		call.Logf("info", "linting %s binaries from %s", in.Source, in.Binaries)
	} else {
		call.Logf("info", "building and linting source package from %s", in.Source)
	}
	call.Progress(-1, "running lintian")
	stop := startHeartbeat(call, "lint", heartbeatInterval)
	res, err := r.Run(ctx, pipelineCommand(lintBody, in.Source, in.Depth, toolArgs...))
	stop()
	if err != nil {
		return nil, err
	}
	out := combine(res)
	if err := relayError(out); err != nil {
		return nil, err
	}
	warnings := warningMarkers(out)
	for _, w := range warnings {
		call.Logf("warn", "%s", w)
	}
	return lintResult{
		Mode:     mode,
		ExitCode: res.ExitCode,
		Summary:  parseLintian(out),
		Warnings: warnings,
		LogTail:  tail(out, 60),
	}, nil
}

func checkWatch(ctx context.Context, call *wormhole.Call, in checkWatchInput) (any, error) {
	if in.Source == "" {
		return nil, fmt.Errorf("source is required")
	}
	r, err := runnerFor(call, "builder")
	if err != nil {
		return nil, err
	}
	defer r.Close()

	call.Logf("info", "checking debian/watch from %s", in.Source)
	stop := startHeartbeat(call, "watch check", heartbeatInterval)
	res, err := r.Run(ctx, pipelineCommand(checkWatchBody, in.Source, in.Depth))
	stop()
	if err != nil {
		return nil, err
	}
	out := combine(res)
	if err := relayError(out); err != nil {
		return nil, err
	}
	w, err := parseWatch(out)
	if err != nil {
		return nil, err
	}
	return w, nil
}

// runnerFor resolves the named exec-endpoint port to a dialed runner.
func runnerFor(call *wormhole.Call, port string) (*wormhole.ExecRunner, error) {
	link, ok := call.Link(port)
	if !ok {
		return nil, fmt.Errorf("no %q builder linked; choose a %s_target", port, port)
	}
	var ep wormhole.ExecEndpointDescriptor
	if err := link.DecodeDescriptor(&ep); err != nil {
		return nil, fmt.Errorf("decoding builder endpoint: %w", err)
	}
	r, err := wormhole.DialExecEndpoint(ep)
	if err != nil {
		return nil, fmt.Errorf("dialing builder: %w", err)
	}
	return r, nil
}
