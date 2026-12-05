package main

import (
	"context"
	"fmt"
	"time"

	"github.com/talhaHavadar/interstellar/pkg/wormhole"
)

type reviewInput struct {
	Source   string `json:"source" jsonschema:"local path to the source tree on the builder, OR a git URL with an optional @<branch-or-tag>; git URLs are cloned into a fresh temp workspace"`
	Depth    int    `json:"depth,omitempty" jsonschema:"git clone depth for a git source (0 = full history)"`
	Binaries string `json:"binaries,omitempty" jsonschema:"optional prebuilt binaries to check: ppa:owner/name (Launchpad PPA), archive (the Debian archive), salsa (the Salsa CI build of the checked-out commit), or local or local:<dist> (builds the binaries with sbuild on the builder, which adds the full build time). Empty means no binary checks. The binaries_fetch step fetches them for the lintian_binary and build_warnings steps. Name and version come from debian/changelog"`
}

type reviewResult struct {
	OverallStatus string `json:"overall_status"` // ok | warn | fail
	// RelayToUser comes right after the verdict for the same truncation
	// reason as FailedSteps, and it is addressed to the user, not the agent.
	RelayToUser []string `json:"relay_to_user,omitempty"`
	// FailedSteps/WarnedSteps are a compact "name: summary" digest, emitted
	// BEFORE the steps array on purpose: MCP clients truncate large tool
	// results from the end, and a live run showed an agent losing exactly
	// the failing steps that way. Even a brutal prefix keeps the verdict.
	FailedSteps []string     `json:"failed_steps,omitempty"`
	WarnedSteps []string     `json:"warned_steps,omitempty"`
	Steps       []reviewStep `json:"steps"`
	Workspace   string       `json:"workspace,omitempty"`
	Seconds     int          `json:"elapsed_seconds"`
}

// review runs the Debian package review checklist on the source tree. Each
// step's outcome is reported individually; per-step failures never abort the
// run, so the agent always sees the full report.
func review(ctx context.Context, call *wormhole.Call, in reviewInput) (any, error) {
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

	call.Logf("info", "running review checklist on %s (can take several minutes per step)", in.Source)
	call.Progress(-1, "executing review steps")
	start := time.Now()
	stop := startHeartbeat(call, "review", heartbeatInterval)
	res, err := r.Run(ctx, pipelineCommand(reviewBody, in.Source, in.Depth, in.Binaries))
	stop()
	if err != nil {
		return nil, err
	}
	out := combine(res)
	steps := parseReviewSteps(out)
	// Script-level failure (e.g. ENABLED_STEPS drift) emits ISPKG_ERROR and
	// produces no step blocks — surface that as a hard error.
	if len(steps) == 0 {
		if e := relayError(out); e != nil {
			return nil, e
		}
		return nil, fmt.Errorf("review produced no step output (exit %d): %s", res.ExitCode, tail(out, 30))
	}
	for _, w := range warningMarkers(out) {
		call.Logf("warn", "%s", w)
	}
	for _, s := range steps {
		switch s.Status {
		case "fail":
			call.Logf("warn", "step %s failed: %s", s.Name, s.Summary)
		case "warn":
			call.Logf("info", "step %s warned: %s", s.Name, s.Summary)
		}
	}
	return buildReviewResult(steps, out, time.Since(start)), nil
}

// buildReviewResult shapes the parsed steps for an LLM consumer whose
// harness may truncate the result: log tails are budgeted by severity and
// failures come first.
func buildReviewResult(steps []reviewStep, out string, elapsed time.Duration) reviewResult {
	trimStepLogs(steps)
	sortStepsBySeverity(steps)
	return reviewResult{
		OverallStatus: overallReviewStatus(steps),
		RelayToUser:   relayMessages(steps),
		FailedSteps:   stepDigest(steps, "fail"),
		WarnedSteps:   stepDigest(steps, "warn"),
		Steps:         steps,
		Workspace:     parseWorkspace(out),
		Seconds:       int(elapsed.Seconds()),
	}
}
