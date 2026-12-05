// Command debian-packager is a wormhole that builds and inspects Debian
// packages through typed, purpose-built operations. Each tool runs a fixed
// command sequence on a builder it reaches through a required exec-endpoint
// port — the admin decides whether that builder is a local container
// (contained-debdev), a remote host, or reserved baremetal; the packager is
// identical in every case and never runs a caller-supplied command.
//
// The agent chooses the builder per call via the core-injected
// `builder_target` argument.
//
// Target configuration (admin-supplied): bind the "builder" port to any
// exec-endpoint target, e.g. a contained-debdev container:
//
//	targets:
//	  local-unstable:
//	    wormhole: contained-debdev
//	    port: exec
//	    config: { image: ghcr.io/talhahavadar/contained-debdev:debian-unstable }
package main

import (
	"github.com/talhaHavadar/interstellar/pkg/wormhole"
)

var version = "dev" // overridden at link time via -ldflags "-X main.version=..."

func main() {
	w := wormhole.New("debian-packager", version,
		"Builds and inspects Debian packages (sbuild, source, lintian, uscan) on a linked builder.")

	w.Require(wormhole.Port{
		Name:        "builder",
		Type:        wormhole.PortTypeExecEndpoint,
		Description: "where build/inspect commands run (e.g. a contained-debdev container)",
	})

	wormhole.AddTool(w, wormhole.Tool[buildBinaryInput]{
		Name:          "build_binary_package",
		Description:   "Build Debian binary packages (.deb) from a source tree with sbuild.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       buildBinaryPackage,
	})
	wormhole.AddTool(w, wormhole.Tool[buildSourceInput]{
		Name:          "build_source_package",
		Description:   "Build a Debian source package (.dsc/.changes) for upload.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       buildSourcePackage,
	})
	wormhole.AddTool(w, wormhole.Tool[lintInput]{
		Name:          "lint",
		Description:   "Build a package from source and run lintian on it, or (with binaries=ppa:owner/name, binaries=archive, binaries=salsa or binaries=local) fetch its prebuilt binaries and lint those.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       lint,
	})
	wormhole.AddTool(w, wormhole.Tool[checkWatchInput]{
		Name:          "check_watch",
		Description:   "Check debian/watch with uscan for a newer upstream release.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       checkWatch,
	})
	wormhole.AddTool(w, wormhole.Tool[reviewInput]{
		Name:          "review",
		Description:   "Run the Debian package review checklist on a source tree and return one report entry per step for the agent to evaluate. Steps cover watch, lintian on the source and on prebuilt binaries (binaries=ppa:owner/name, binaries=archive, binaries=salsa or binaries=local), build-log warnings, Salsa CI job results, debian/copyright format and coverage, a prescan for prebuilt files and non-free licence wording, DEP-3 patch headers, debian/control, symbols, changelog, hardening, autopkgtest and upstream metadata. Pass every relay_to_user message to the user verbatim. Each step's agent_hint says how to grade its findings.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       review,
	})
	wormhole.AddTool(w, wormhole.Tool[policyInput]{
		Name:          "policy_lookup",
		Description:   "Read Debian reference documents from the Debian archive's own text: Debian Policy, its upgrading checklist, the machine-readable copyright format, the FHS, the autopkgtest specification (from the autopkgtest package), the Perl and Menu sub-policies and the debconf specification. Read the Policy section before citing it in a finding, and give the section number. With no section or search it returns the table of contents (and the Policy version for doc=policy). With section it returns that section's text, or its subsection list when the text is long. With search it returns matching lines with their section numbers. The result's source says which package and version the text came from.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       policyLookup,
	})
	wormhole.AddTool(w, wormhole.Tool[compatInput]{
		Name:          "debhelper_at_compat",
		Description:   "Answer what debhelper does at a given compat level, from the debhelper-compat-upgrade-checklist(7) man page: the status of each level (deprecated, discouraged, supported, recommended, experimental) and the changes per level, with applies=true for the changes already in effect at the level. Check this before reporting something debhelper may do itself at the package's compat level, such as a missing call or an unneeded override. With command it also returns the lines of that command's man page that mention compat levels. With search it returns only changes and lines containing the word.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       debhelperAtCompat,
	})
	wormhole.AddTool(w, wormhole.Tool[packageInfoInput]{
		Name:          "package_info",
		Description:   "Look up package names in the Debian archive: versions in unstable and experimental with Source, Architecture, Depends, Provides and Multi-Arch, the providers of a virtual package, the rmadison rows for every suite, and whether the package is waiting in the NEW queue. Each package gets a status of in-archive, virtual, in-new or not-found. Use it to check that a dependency exists, can be satisfied, or is waiting in NEW before reporting it missing.",
		Capabilities:  []wormhole.Capability{wormhole.CapExecScoped, wormhole.CapNetwork},
		RequiresPorts: []string{"builder"},
		Handler:       packageInfo,
	})

	w.Serve()
}
