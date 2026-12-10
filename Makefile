BUILD_DIR := build
# $(abspath) 按空格拆分参数，带空格的 bundle 路径必须由无空格的绝对
# BUILD_DIR 拼出，不能整体交给 abspath/realpath。
BUILD_DIR_ABS := $(abspath $(BUILD_DIR))
# Debug is the only development identity. A caller still passing another
# channel fails here instead of silently getting a Debug build.
DEVELOPMENT_CHANNEL ?= debug
ifneq ($(DEVELOPMENT_CHANNEL),debug)
$(error DEVELOPMENT_CHANNEL must be debug, the only development identity)
endif
DEVELOPMENT_CONFIGURATION := Debug
APP_BUNDLE_NAME := XDial Debug.app
DEVELOPMENT_DERIVED_DATA := $(BUILD_DIR)/macos-debug-xcode
DEVELOPMENT_PRODUCT := $(DEVELOPMENT_DERIVED_DATA)/Build/Products/$(DEVELOPMENT_CONFIGURATION)/$(APP_BUNDLE_NAME)
APP_BUNDLE := $(BUILD_DIR)/$(APP_BUNDLE_NAME)
APP_BUNDLE_ABS := $(BUILD_DIR_ABS)/$(APP_BUNDLE_NAME)
RELEASE_BUNDLE := $(BUILD_DIR)/release/XDial.app
RELEASE_TAG ?=
RELEASE_BUILD_NUMBER ?=
RELEASE_UPDATE_ACCEPTANCE_ID ?=
# 通道只决定标签语法、源分支、说明文件和写入哪份清单；stable 与 beta 都构建正式身份。
RELEASE_CHANNEL ?= stable
RELEASE_NOTES_FILE ?= $(if $(filter beta,$(RELEASE_CHANNEL)),BETA_RELEASE_NOTES.md,RELEASE_NOTES.md)
# 发 stable 时，若 beta.json 的条目会让开着 beta 的用户报 build_not_newer，
# publish 要求写明同批的后续动作：republish 或 withdraw。
RELEASE_BETA_FOLLOWUP ?=
RELEASE_CONTRACT_SCRIPT ?= scripts/release-contract.sh
RELEASE_CONTRACT := XDIAL_RELEASE_CHANNEL=$(RELEASE_CHANNEL) $(RELEASE_CONTRACT_SCRIPT)
# 版本号与源分支都由合约按通道给出；stable 的版本号仍是去掉 v 的标签。
RELEASE_VERSION = $(shell $(RELEASE_CONTRACT) version-from-tag "$(RELEASE_TAG)")
RELEASE_BRANCH = $(shell $(RELEASE_CONTRACT) release-branch)
# beta 必须包含最新的正式标签，所以同时刷新 v* 标签；不带 +，本地标签与远端不同就失败。
RELEASE_TAG_REFSPEC = $(if $(filter beta,$(RELEASE_CHANNEL)), 'refs/tags/v*:refs/tags/v*')
RELEASE_ARCHIVE = $(BUILD_DIR)/release/XDial-$(RELEASE_TAG).zip
RELEASE_NOTARIZATION_LOG = $(BUILD_DIR)/release/XDial-$(RELEASE_TAG)-notarization.json
GOBIN := $(shell go env GOPATH)/bin
VERSION := $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
PLIST_VERSION := $(patsubst v%,%,$(VERSION))
GO_LDFLAGS := -X main.version=$(VERSION)
# macOS 只会替换构建号更高的 System Extension。Debug 构建若反复使用
# project.yml 里的固定号，宿主 App 虽然已经更新，Provider 仍可能继续运行旧代码，
# 而 properties API 又会因为版本号相同误报 ready。一次 make 调用内复用同一个
# Unix 时间戳，确保 host 与 extension 配套且每次本地构建都能被系统识别为升级。
DEBUG_BUILD_VERSION ?= $(shell date +%s)
DESKTOP_GO_TAGS := with_gvisor,with_utls
MOBILE_LIBBOX_TAGS := with_gvisor,with_utls,xdial_omit_tailssh
MACOS_LIBBOX_FRAMEWORK := $(BUILD_DIR)/frameworks/macos/Libbox.xcframework
MACOS_LIBBOX_BINARY := $(MACOS_LIBBOX_FRAMEWORK)/macos-arm64_x86_64/Libbox.framework/Libbox
LIBBOX_GO_SOURCES := $(shell find core -type f -name '*.go' ! -name '*_test.go')
PATCHED_GO_SCRIPT := scripts/prepare-patched-go-mod.sh
PATCHED_GO_DIR := $(abspath $(BUILD_DIR)/patched-go)
PATCHED_MODFILE := $(PATCHED_GO_DIR)/xdial.mod
PATCHED_WORKFILE := $(PATCHED_GO_DIR)/xdial.work
PATCHED_GO_INPUTS_CURRENT := $(shell bash $(PATCHED_GO_SCRIPT) --check >/dev/null 2>&1 && printf yes)
# gomobile replaces GOFLAGS in its per-architecture child process. GOWORK is
# preserved, so it is the authoritative mapping to the patched Tailscale module.
PATCHED_GO_ENV = GOWORK='$(PATCHED_WORKFILE)' GOFLAGS=
SING_BOX_TEST_BINARY := $(abspath $(BUILD_DIR)/tools/sing-box)
MACOS_ICON_GENERATOR := scripts/generate-macos-app-icon/main.swift
MACOS_ICON_GENERATOR_BINARY := $(BUILD_DIR)/generate-app-icon
MACOS_ICON_SOURCE := ios/XDialShared/DialGlyph.swift macos/Sources/XDial/AppIcon.swift macos/Sources/XDial/RotaryDial.swift
MACOS_BRAND_PALETTE_SOURCE := macos/Sources/XDial/XDialBrandPalette.swift
MOBILE_ICON_GENERATOR := scripts/generate-mobile-app-icons/main.swift
MOBILE_ICON_GENERATOR_BINARY := $(BUILD_DIR)/generate-mobile-app-icons
MACOS_APP_LAUNCH_POLICY_SOURCE := macos/Sources/XDial/ApplicationLaunchPolicy.swift
MACOS_APP_LAUNCHER_SOURCE := tools/launch-macos-app.swift
MACOS_APP_LAUNCHER := $(BUILD_DIR)/launch-macos-app
MACOS_APP_LAUNCHER_ABS := $(BUILD_DIR_ABS)/launch-macos-app
# SMAppService 要求签名身份跨构建稳定：ad-hoc 签名每次构建身份都变，
# 系统会把重编后的 daemon 当新程序、要求重新批准。默认用开发者证书
# （partial match，本机唯一），无证书环境可 SIGN_IDENTITY=- 回落 ad-hoc。
SIGN_IDENTITY ?= Apple Development
MACOS_DEBUG_XCODEBUILD_FLAGS ?=
MACOS_TEST_XCODEBUILD_FLAGS ?=
MACOS_MINIMUM_SYSTEM_VERSION := 15.0
MACOS_CGO_CFLAGS ?= $(shell go env CGO_CFLAGS)
MACOS_CGO_CXXFLAGS ?= $(shell go env CGO_CXXFLAGS)
GO_TARGET_OS := $(if $(strip $(GOOS)),$(GOOS),$(shell go env GOOS))
# MACOSX_DEPLOYMENT_TARGET controls the final external link. The explicit cgo
# flags also compile every native object for the same target. Apply them only
# when Go is targeting Darwin so the cli targets remain cross-platform.
ifeq ($(GO_TARGET_OS),darwin)
MACOS_GO_BUILD_ENV = MACOSX_DEPLOYMENT_TARGET='$(MACOS_MINIMUM_SYSTEM_VERSION)' \
	CGO_CFLAGS='$(MACOS_CGO_CFLAGS) -mmacosx-version-min=$(MACOS_MINIMUM_SYSTEM_VERSION)' \
	CGO_CXXFLAGS='$(MACOS_CGO_CXXFLAGS) -mmacosx-version-min=$(MACOS_MINIMUM_SYSTEM_VERSION)'
else
MACOS_GO_BUILD_ENV =
endif
MACOS_DEPLOYMENT_VERIFIER := scripts/verify-macos-deployment-target.py
MACOS_COMPONENT_NAMES_VERIFIER := scripts/verify-macos-component-names.py

.PHONY: all cli cli-debug app ci-macos-build macos-identity-contract release-inputs release-helper release-app release publish test-release-contract restart inspector clean prepare-patched-go public-content-gate go-vet go-build test test-patched-tailscale test-patched-sing-box test-patched-sslcon test-macos-transaction test-smoke sing-box-test-validator check-mobile-libbox-deps libbox-xcframework libbox-ios-xcframework libbox-macos-xcframework appletv ios mobile-app-icons FORCE_PATCHED_GO

$(MACOS_ICON_GENERATOR_BINARY): $(MACOS_BRAND_PALETTE_SOURCE) $(MACOS_ICON_SOURCE) $(MACOS_ICON_GENERATOR)
	@mkdir -p "$(BUILD_DIR)"
	xcrun swiftc $(MACOS_BRAND_PALETTE_SOURCE) $(MACOS_ICON_SOURCE) $(MACOS_ICON_GENERATOR) \
		-o "$(MACOS_ICON_GENERATOR_BINARY)"

macos/AppIcon.icns: $(MACOS_ICON_GENERATOR_BINARY)
	@rm -rf "$(BUILD_DIR)/AppIcon.iconset"
	@mkdir -p "$(BUILD_DIR)/AppIcon.iconset"
	"$(MACOS_ICON_GENERATOR_BINARY)" "$(BUILD_DIR)/AppIcon.iconset"
	iconutil -c icns "$(BUILD_DIR)/AppIcon.iconset" \
		-o macos/AppIcon.icns

macos/SettingsDockIcon.icns: $(MACOS_ICON_GENERATOR_BINARY)
	@rm -rf "$(BUILD_DIR)/SettingsDockIcon.iconset"
	@mkdir -p "$(BUILD_DIR)/SettingsDockIcon.iconset"
	"$(MACOS_ICON_GENERATOR_BINARY)" \
		"$(BUILD_DIR)/SettingsDockIcon.iconset" --dock
	iconutil -c icns "$(BUILD_DIR)/SettingsDockIcon.iconset" \
		-o macos/SettingsDockIcon.icns

# iOS / tvOS 位图图标由同一份拨号盘几何生成，落到 asset catalog 后需提交；
# 不进入日常构建，改图标后手动执行。
$(MOBILE_ICON_GENERATOR_BINARY): $(MACOS_BRAND_PALETTE_SOURCE) $(MACOS_ICON_SOURCE) $(MOBILE_ICON_GENERATOR)
	@mkdir -p "$(BUILD_DIR)"
	xcrun swiftc $(MACOS_BRAND_PALETTE_SOURCE) $(MACOS_ICON_SOURCE) $(MOBILE_ICON_GENERATOR) \
		-o "$(MOBILE_ICON_GENERATOR_BINARY)"

mobile-app-icons: $(MOBILE_ICON_GENERATOR_BINARY)
	"$(MOBILE_ICON_GENERATOR_BINARY)" "$(CURDIR)"

$(MACOS_APP_LAUNCHER): $(MACOS_APP_LAUNCH_POLICY_SOURCE) $(MACOS_APP_LAUNCHER_SOURCE)
	@mkdir -p "$(BUILD_DIR)"
	xcrun swiftc -O $(MACOS_APP_LAUNCH_POLICY_SOURCE) $(MACOS_APP_LAUNCHER_SOURCE) \
		-o "$(MACOS_APP_LAUNCHER)"

# 组装 .app bundle。$(1)=swift 产物目录(debug/release) $(2)=bundle 路径
define assemble_app
	@mkdir -p "$(2)/Contents/MacOS" "$(2)/Contents/Resources" "$(2)/Contents/Library/LaunchDaemons"
	@cp $(BUILD_DIR)/macos/$(1)/XDial "$(2)/Contents/MacOS/XDial"
	@cp $(BUILD_DIR)/xdial "$(2)/Contents/MacOS/xdial-daemon"
	@cp macos/Info.plist "$(2)/Contents/Info.plist"
	@cp macos/AppIcon.icns "$(2)/Contents/Resources/AppIcon.icns"
	@cp macos/com.xd.xdial.app.daemon.plist "$(2)/Contents/Library/LaunchDaemons/"
	@plutil -replace CFBundleExecutable -string XDial "$(2)/Contents/Info.plist"
	@plutil -replace CFBundleIdentifier -string com.xd.xdial.app "$(2)/Contents/Info.plist"
	@plutil -replace CFBundleName -string XDial "$(2)/Contents/Info.plist"
	@plutil -replace CFBundleVersion -string "$(PLIST_VERSION)" "$(2)/Contents/Info.plist"
	@plutil -replace CFBundleShortVersionString -string "$(PLIST_VERSION)" "$(2)/Contents/Info.plist"
	@plutil -replace LSMinimumSystemVersion -string "15.0" "$(2)/Contents/Info.plist"
	@codesign -f -s "$(SIGN_IDENTITY)" -i com.xd.xdial.app.helper --entitlements macos/XDialDaemon.entitlements "$(2)/Contents/MacOS/xdial-daemon"
	@codesign -f -s "$(SIGN_IDENTITY)" "$(2)"
endef

# with_gvisor:core/libbox 的离线数据面集成测试(dataplane_test.go)需要 sing-tun 的
# gVisor 用户态栈才能在纯内存里跑通 TUN→路由→outbound 链路(system 栈依赖 OS 内核
# 回环,离线 fake tun 用不了)。该 tag 也是 tvOS NE 真机运行时实际需要的栈,加在这里
# 不影响其它包。
# Parse-time content validation avoids timestamp-only patch deletion checks. A
# stale input set gains a phony prerequisite, so Make propagates the rebuilt
# workfile to downstream XCFramework rules; a fresh set remains untouched.
ifneq ($(PATCHED_GO_INPUTS_CURRENT),yes)
$(PATCHED_WORKFILE): FORCE_PATCHED_GO
endif
$(PATCHED_WORKFILE):
	bash $(PATCHED_GO_SCRIPT)

prepare-patched-go: $(PATCHED_WORKFILE)

public-content-gate:
	bash scripts/check-public-content.sh

# 正式版、beta 与 Debug 共享的持久格式和跨进程协议版本只能经 main 演进（D22）。
# 作为 make test 的前置，CI 的 Go job 在 "go test" 一步执行。make test 的 go test 只覆盖
# ./core/...，cmd/xdial 里的契约单测在这里单独跑。
.PHONY: test-version-contract
test: test-version-contract
test-version-contract: $(PATCHED_WORKFILE)
	python3 -m unittest discover -s test -p 'version_constants_test.py'
	$(PATCHED_GO_ENV) go test -tags '$(MOBILE_LIBBOX_TAGS)' ./cmd/xdial/ -run '^(TestRegistrationHandoffWireVersionsArePinned|TestRegistrationIntentVersionIsPinned)$$' -v -count=1

go-vet: $(PATCHED_WORKFILE)
	$(PATCHED_GO_ENV) go vet ./...

go-build: $(PATCHED_WORKFILE)
	$(PATCHED_GO_ENV) go build ./...

test-patched-tailscale: $(PATCHED_WORKFILE)
	$(PATCHED_GO_ENV) go test \
		github.com/sagernet/tailscale/derp/derphttp \
		github.com/sagernet/tailscale/net/netns \
		github.com/sagernet/tailscale/wgengine/magicsock \
		github.com/sagernet/tailscale/ipn/ipnlocal \
		-run '^(TestResetNetInfoLast|TestDERPActiveWaitsForStartGate|TestXDial.*)$$' \
		-count=1

test-patched-sing-box: $(PATCHED_WORKFILE)
	$(PATCHED_GO_ENV) go test -tags '$(DESKTOP_GO_TAGS)' \
		github.com/sagernet/sing-box/protocol/tailscale \
		github.com/sagernet/sing-box/dns \
		github.com/sagernet/sing-box/dns/transport/hosts \
		github.com/sagernet/sing-box/dns/transport/local \
		github.com/sagernet/sing-box/protocol/direct \
		github.com/sagernet/sing-box/protocol/socks \
		github.com/sagernet/sing-box/route \
		-run '^TestXDial.*$$' \
		-count=1

test-patched-sslcon: $(PATCHED_WORKFILE)
	cd $(PATCHED_GO_DIR)/sslcon && \
		GOWORK='$(PATCHED_WORKFILE)' GOFLAGS= go test -race \
			./auth ./rpc ./session ./utils ./vpn -count=1

test: public-content-gate $(PATCHED_WORKFILE) test-patched-tailscale test-patched-sing-box test-patched-sslcon sing-box-test-validator
	PATH="$(dir $(SING_BOX_TEST_BINARY)):$(PATH)" $(PATCHED_GO_ENV) go test -tags '$(MOBILE_LIBBOX_TAGS)' ./core/... ./cmd/xdial/ -v -count=1

test-release-contract:
	bash test/release_contract_test.sh
	python3 -m unittest discover -s test -p 'publish_release_test.py'
	python3 -m unittest discover -s test -p 'build_update_acceptance_test.py'
	python3 -m unittest discover -s test -p 'restart_macos_test.py'
	python3 -m unittest discover -s test -p 'component_names_test.py'

# Fixture repositories and plists only; plutil keeps it in the macOS CI job.
.PHONY: test-debug-rollback
test-debug-rollback:
	bash test/check_debug_rollback_test.sh

# Opt-in macOS login-session check: launches only isolated fixture apps.
.PHONY: test-installation-launch
test-installation-launch:
	bash test/installation_launch_test.sh

macos-identity-contract:
	cd macos && xcodegen generate
	bash scripts/verify-macos-identity-contract.sh

test-macos-transaction: test-release-contract test-debug-rollback macos-identity-contract
	@! rg -n 'probeNetwork|127\.0\.0\.1:9090|test-out' macos/Sources/XDial
	@test "$$(rg -l 'willSleepNotification' macos/Sources/XDial macos/Shared | sort)" = macos/Sources/XDial/AppState.swift
	@! rg -n 'screensDidSleepNotification|systemIsSleeping|sawUnavailablePath' macos/Sources/XDial macos/Shared
	@rg -q 'engine\.systemWillSleep\(\)' macos/Sources/XDial/AppState.swift
	@rg -q 'powerLifecycleGate\.noteSystemWillSleep\(\)' macos/Sources/XDial/TransparentProxyManager.swift
	@rg -q 'connection\.forceCancel\(\)' macos/Shared/RelayConnectionCancellation.swift
	@! rg -n '(connection|control|currentRelay|relay)\??\.cancel\(\)' macos/TransparentProxyExtension/TCPFlowSOCKSRelay.swift macos/TransparentProxyExtension/UDPFlowSOCKSRelay.swift
	@test "$$(rg -c 'NETransparentProxyNetworkSettings\(' macos/TransparentProxyExtension/TransparentProxyProvider.swift)" = 1
	@rg -q 'settings\.excludedNetworkRules' macos/TransparentProxyExtension/TransparentProxyProvider.swift
	@rg -q 'TransparentProxyNetworkRulePlan\.interfaceScopedRemoteNetworks' macos/TransparentProxyExtension/TransparentProxyProvider.swift
	@rg -q 'TransparentProxyBoundLinkLocalPolicy\.shouldLeaveInUnderlay' macos/TransparentProxyExtension/TransparentProxyProvider.swift
	@rg -q 'UnderlayProviderFlowPolicy\.isUnderlayProvider' macos/TransparentProxyExtension/TransparentProxyProvider.swift
	@rg -q 'UnderlayIPv6TLSProbe\.probe' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@! rg -n 'LibboxResolveServerIPv4' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'LibboxResolveVPNServer' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'GenerateTransparentProxySessionWithCapabilitiesAndCallback' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'GenerateTransparentProxySessionWithLineCapabilitiesAndCallback' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'probeOutboundTLSCapabilities' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'probePreparedSwitchOutboundTLSCapabilities' macos/TransparentProxyExtension/EmbeddedSingBoxRuntime.swift
	@rg -q 'directIPv6Available' core/config/generator.go core/libbox/configgen.go
	@! rg -n 'xdial_reresolve_ipv(4|6)_flow_domains' core/config/generator.go
	@test "$$(rg -l 'setActivationPolicy\(' macos/Sources/XDial macos/SettingsDockUI --glob '*.swift' | sort)" = "$$(printf '%s\n' macos/SettingsDockUI/main.swift macos/Sources/XDial/SettingsLayoutPreview.swift macos/Sources/XDial/XDialApp.swift)"
	@! rg -n 'NSApp\.setActivationPolicy\(\.regular\)' macos/Sources/XDial/XDialApp.swift
	@rg -q 'NSApp\.setActivationPolicy\(\.accessory\)' macos/Sources/XDial/XDialApp.swift
	@rg -q 'setActivationPolicy\(\.regular\)' macos/SettingsDockUI/main.swift
	@rg -q 'SettingsDockProxyCoordinator\.shared\.present' macos/Sources/XDial/XDialApp.swift
	@rg -q 'SettingsDockProxyCoordinator\.shared\.dismiss' macos/Sources/XDial/XDialApp.swift
	@! rg -n 'NSApp\.hide\(' macos/Sources/XDial/XDialApp.swift
	@rg -q 'NSApp\.deactivate\(\)' macos/Sources/XDial/XDialApp.swift
	@! rg -n '/usr/bin/open|open -n' scripts/restart-macos-app.sh macos/Sources/XDial/ApplicationRelocator.swift
	@test "$$(awk '/^restart:/ { recipe = 1; next } recipe && !/^\t/ { exit } recipe && /check-debug-rollback\.sh/ { print "check" } recipe && /\$$\(MAKE\) app / { print "build" } recipe && /restart-macos-app\.sh/ { print "install" }' Makefile | paste -sd ' ' -)" = 'check build check install'
	@rg -q 'ApplicationLaunchPolicy\.configure' tools/launch-macos-app.swift macos/Sources/XDial/ApplicationRelocator.swift macos/Sources/XDial/SettingsDockProxyCoordinator.swift
	@rg -q 'addsToRecentItems = false' macos/Sources/XDial/ApplicationLaunchPolicy.swift
	@! rg -n '@State[^\n]*dismissedScenarioSwitchFailure' macos/Sources/XDial/MainPopover.swift
	@rg -q 'state\.dismissScenarioSwitchFailure\(' macos/Sources/XDial/MainPopover.swift
	@rg -q 'MenuBarErrorPresentationPolicy\.hasError\(' macos/Sources/XDial/AppState.swift
	@test "$$(plutil -extract LSUIElement raw macos/Info.plist)" = true
	@rg -q '^[[:space:]]+LSUIElement: true$$' macos/project.yml
	@! rg -n 'URLSession|ip-api\.com' macos/Sources/XDial/NetworkInfo.swift
	@# XDialReleaseTag only tells an installed beta apart; it never replaces or locks stable.json or authorizes a bundle.
	@test "$$(rg -l 'XDialReleaseTag|releaseTagInfoKey' macos/Sources macos/Shared | sort)" = macos/Sources/XDial/AppUpdateChecker.swift
	@! awk '/^(enum AutomaticUpdateBundlePolicy|struct AppUpdateFeedConfiguration)/,/^}/' macos/Sources/XDial/AppUpdateTransaction.swift macos/Sources/XDial/AppUpdateReleaseLookup.swift | rg -n 'InstalledRelease|ReleaseTag'
	@! rg -n 'InstalledRelease|ReleaseTag' macos/Sources/XDial/ApplicationRelocator.swift
	@# Every installer, --install-only included, rechecks the downgrade gate under the installation lock.
	@rg -U -q 'private static func install\((?s:.)*?withExclusiveAccess \{(?s:.)*?BundleBuildNumber\.installationLowersBuild\((?s:.)*?try artifacts\.perform' macos/Sources/XDial/ApplicationRelocator.swift
	@! rg -U -n '\.on(Appear|Disappear)[[:space:]]*\{[^}]{0,500}(probeNetwork|prepareTailscale|closeTailscaleSetup|URLSession|127\.0\.0\.1:9090)' macos/Sources/XDial/SettingsView.swift
	@test "$$(rg -U -o 'AXUIElementCopyAttributeValue\([^)]*kAXValueAttribute' macos/Sources/XDial/DebugServer.swift | wc -l | tr -d ' ')" -eq 1
	@rg -U -q 'private static func safeAXValue\([^}]+guard subrole != secureTextFieldSubrole else \{ return nil \}[^}]+guard role as\? String != kAXTextAreaRole else \{ return nil \}[^}]+AXUIElementCopyAttributeValue\([^)]*kAXValueAttribute' macos/Sources/XDial/DebugServer.swift
	@rg -q 'safeAXValue\(el, subrole: subrole\)' macos/Sources/XDial/DebugServer.swift
	@rg -q 'safeAXStringValue\(' macos/Sources/XDial/DebugServer.swift
	@! rg -n 'str\([^)]*kAXValueAttribute' macos/Sources/XDial/DebugServer.swift
	@test "$$(rg -n 'statusHandler\?\(' macos/Sources/XDial/TransparentProxyManager.swift | wc -l | tr -d ' ')" -eq 1
	@rg -U -q 'private func publishRuntimeStatus\([^}]+TransparentProxyRuntimeGate\.resolve' macos/Sources/XDial/TransparentProxyManager.swift
	@# Provider messages reuse the held manager; a preferences load per message leaks a NETunnelProviderSession each time.
	@! rg -n 'withExistingManager\(purpose: \.diagnostics' macos/Sources/XDial/TransparentProxyManager.swift
	@# macOS NETransparentProxyManager with On-Demand installs a compulsory NECP agent while disconnected/connecting, blackholing host TCP and deadlocking Underlay capture.
	@! rg -n 'isOnDemandEnabled[[:space:]]*=[[:space:]]*true|NEOnDemandRuleConnect' macos/Sources macos/Shared macos/TransparentProxyExtension
	@rg -q 'TransparentProxyOnDemandPolicy\.needsDisarm' macos/Sources/XDial/TransparentProxyManager.swift
	cd macos && xcodegen generate
	xcodebuild -project macos/XDial.xcodeproj -scheme XDialTests \
		-configuration Debug -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(BUILD_DIR)/macos-tests \
		$(MACOS_TEST_XCODEBUILD_FLAGS) test

test-smoke: $(PATCHED_WORKFILE) sing-box-test-validator
	PATH="$(dir $(SING_BOX_TEST_BINARY)):$(PATH)" $(PATCHED_GO_ENV) go test ./core/config/ -run TestSmoke -v -count=1 -timeout 120s

all: cli app

cli: $(PATCHED_WORKFILE)
	@mkdir -p $(BUILD_DIR)
	$(MACOS_GO_BUILD_ENV) $(PATCHED_GO_ENV) go build -tags '$(DESKTOP_GO_TAGS)' -ldflags "$(GO_LDFLAGS)" -o $(BUILD_DIR)/xdial ./cmd/xdial/

# Debug helper has its own executable so release builds cannot overwrite it.
cli-debug: $(PATCHED_WORKFILE)
	@mkdir -p $(BUILD_DIR)
	$(MACOS_GO_BUILD_ENV) $(PATCHED_GO_ENV) go build -tags '$(DESKTOP_GO_TAGS)' -ldflags "$(GO_LDFLAGS) -X main.buildFlavor=debug" -o $(BUILD_DIR)/xdial-debug ./cmd/xdial/

# Development builds include DebugServer and must never be distributed.
.PHONY: app-debug test-scenario-layout
app-debug: app

test-scenario-layout:
	python3 test/scenario_layout_test.py "$(APP_BUNDLE)"

app: cli-debug $(MACOS_LIBBOX_BINARY) macos/AppIcon.icns macos/SettingsDockIcon.icns $(MACOS_APP_LAUNCHER) macos-identity-contract
	xcodebuild -project macos/XDial.xcodeproj -scheme XDialTransparentProxy -configuration $(DEVELOPMENT_CONFIGURATION) \
		-destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(DEVELOPMENT_DERIVED_DATA) \
		CURRENT_PROJECT_VERSION=$(DEBUG_BUILD_VERSION) \
		XDIAL_SOURCE_REVISION=$$(git rev-parse HEAD) \
		$(MACOS_DEBUG_XCODEBUILD_FLAGS) build
	xcodebuild -project macos/XDial.xcodeproj -scheme XDial -configuration $(DEVELOPMENT_CONFIGURATION) \
		-destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(DEVELOPMENT_DERIVED_DATA) \
		CURRENT_PROJECT_VERSION=$(DEBUG_BUILD_VERSION) \
		XDIAL_SOURCE_REVISION=$$(git rev-parse HEAD) \
		$(MACOS_DEBUG_XCODEBUILD_FLAGS) build
	@test "$$(plutil -extract LSUIElement raw '$(DEVELOPMENT_PRODUCT)/Contents/Info.plist')" = true
	@test "$$(plutil -extract LSUIElement raw '$(DEVELOPMENT_PRODUCT)/Contents/Helpers/XDial Settings UI.app/Contents/Info.plist')" = false
	@test "$$(plutil -extract CFBundleDisplayName raw '$(DEVELOPMENT_PRODUCT)/Contents/Helpers/XDial Settings UI.app/Contents/Info.plist')" = '$(basename $(APP_BUNDLE_NAME))'
	@test -f '$(DEVELOPMENT_PRODUCT)/Contents/Helpers/XDial Settings UI.app/Contents/Resources/SettingsDockIcon.icns'
	rm -rf "$(APP_BUNDLE)"
	ditto "$(DEVELOPMENT_PRODUCT)" "$(APP_BUNDLE)"
	python3 scripts/verify-macos-debug-app.py "$(APP_BUNDLE)"

# GitHub 托管 runner 不持有 System Extension 的签名证书和 provisioning profile。
# 这里分别编译 Debug / Release 的扩展与宿主，只验证源码和链接；产物没有签名、不可分发。
ci-macos-build: cli cli-debug $(MACOS_LIBBOX_BINARY) macos/AppIcon.icns macos/SettingsDockIcon.icns macos-identity-contract
	@set -e; for configuration in Debug Release; do \
		xcodebuild -project macos/XDial.xcodeproj -scheme XDialTransparentProxy \
			-configuration "$$configuration" -destination 'platform=macOS,arch=arm64' \
			-derivedDataPath $(BUILD_DIR)/macos-xcode-ci CODE_SIGNING_ALLOWED=NO build; \
		xcodebuild -project macos/XDial.xcodeproj -scheme XDial \
			-configuration "$$configuration" -destination 'platform=macOS,arch=arm64' \
			-derivedDataPath $(BUILD_DIR)/macos-xcode-ci CODE_SIGNING_ALLOWED=NO build; \
		case "$$configuration" in Debug) product_name='XDial Debug';; *) product_name=XDial;; esac; \
		test "$$(plutil -extract LSUIElement raw "$(BUILD_DIR)/macos-xcode-ci/Build/Products/$$configuration/$$product_name.app/Contents/Info.plist")" = true; \
		python3 $(MACOS_DEPLOYMENT_VERIFIER) "$(BUILD_DIR)/macos-xcode-ci/Build/Products/$$configuration/$$product_name.app" >/dev/null; \
		python3 $(MACOS_COMPONENT_NAMES_VERIFIER) "$(BUILD_DIR)/macos-xcode-ci/Build/Products/$$configuration/$$product_name.app" "$$product_name" >/dev/null; \
	done

# Release 的 marketing version 只来自 RELEASE_TAG；build number 是独立、
# 单调递增的安装身份。release-app 只产生待公证的签名 app，不能分发；
# 分发一律使用 make release 在所有门禁后产生的 zip。
release-inputs:
	@$(RELEASE_CONTRACT) validate-inputs "$(RELEASE_TAG)" "$(RELEASE_BUILD_NUMBER)"
	@$(RELEASE_CONTRACT) validate-notes "$(RELEASE_TAG)" "$(RELEASE_NOTES_FILE)"
	@python3 -c 'import re,sys; sys.exit(0 if not sys.argv[1] or re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,79}", sys.argv[1]) else "invalid update acceptance ID")' "$(RELEASE_UPDATE_ACCEPTANCE_ID)"
	@if [ -z "$(RELEASE_UPDATE_ACCEPTANCE_ID)" ]; then \
		git fetch --no-tags origin \
			+refs/heads/$(RELEASE_BRANCH):refs/remotes/origin/$(RELEASE_BRANCH)$(RELEASE_TAG_REFSPEC) || exit 1; \
		$(RELEASE_CONTRACT) assert-git-tag "$(RELEASE_TAG)"; \
	else \
		echo "acceptance build: $(RELEASE_CHANNEL) tag/$(RELEASE_BRANCH) gate is intentionally skipped"; \
	fi

# Go 按编译时的 git status 记录 helper 的 vcs.modified，而图标目标会重写已跟踪的
# .icns，所以 helper 紧跟在确认工作树干净的 release-inputs 之后、其他前置目标之前编译。
release-helper: release-inputs $(PATCHED_WORKFILE)
	@mkdir -p $(BUILD_DIR)
	$(MACOS_GO_BUILD_ENV) $(PATCHED_GO_ENV) go build -tags '$(DESKTOP_GO_TAGS)' -trimpath \
		-ldflags "-X main.version=$(RELEASE_TAG) -s -w" \
		-o $(BUILD_DIR)/xdial ./cmd/xdial/

release-app: release-helper $(MACOS_LIBBOX_BINARY) macos/AppIcon.icns macos/SettingsDockIcon.icns macos-identity-contract
	xcodebuild -project macos/XDial.xcodeproj -scheme XDialTransparentProxy -configuration Release \
		-destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(BUILD_DIR)/macos-xcode-release \
		MARKETING_VERSION="$(RELEASE_VERSION)" \
		CURRENT_PROJECT_VERSION="$(RELEASE_BUILD_NUMBER)" \
		XDIAL_UPDATE_ACCEPTANCE_ID="$(RELEASE_UPDATE_ACCEPTANCE_ID)" \
		XDIAL_RELEASE_TAG="$(RELEASE_TAG)" \
		build
	xcodebuild -project macos/XDial.xcodeproj -scheme XDial -configuration Release \
		-destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(BUILD_DIR)/macos-xcode-release \
		MARKETING_VERSION="$(RELEASE_VERSION)" \
		CURRENT_PROJECT_VERSION="$(RELEASE_BUILD_NUMBER)" \
		XDIAL_UPDATE_ACCEPTANCE_ID="$(RELEASE_UPDATE_ACCEPTANCE_ID)" \
		XDIAL_RELEASE_TAG="$(RELEASE_TAG)" \
		build
	@test "$$(plutil -extract LSUIElement raw '$(BUILD_DIR)/macos-xcode-release/Build/Products/Release/XDial.app/Contents/Info.plist')" = true
	rm -rf "$(RELEASE_BUNDLE)"
	ditto "$(BUILD_DIR)/macos-xcode-release/Build/Products/Release/XDial.app" "$(RELEASE_BUNDLE)"
	@test "$$(plutil -extract LSUIElement raw '$(RELEASE_BUNDLE)/Contents/Info.plist')" = true
	@$(RELEASE_CONTRACT) verify-app "$(RELEASE_BUNDLE)" \
		"$(RELEASE_TAG)" "$(RELEASE_BUILD_NUMBER)"
	@echo "signed release app (not yet distributable): $(RELEASE_BUNDLE)"

release: release-app
	@$(RELEASE_CONTRACT) notarize "$(RELEASE_BUNDLE)" \
		"$(RELEASE_TAG)" "$(RELEASE_BUILD_NUMBER)" \
		"$(RELEASE_NOTARIZATION_LOG)"
	@$(RELEASE_CONTRACT) archive "$(RELEASE_BUNDLE)" \
		"$(RELEASE_TAG)" "$(BUILD_DIR)/release"
	@$(RELEASE_CONTRACT) verify-archive "$(RELEASE_ARCHIVE)" \
		"$(RELEASE_TAG)" "$(RELEASE_BUILD_NUMBER)"
	@echo "release archive: $(RELEASE_ARCHIVE)"
	@echo "release checksum: $(RELEASE_ARCHIVE).sha256"

# 显式公开已验收的 Release，再触发 xindong/xdial-updates 的 Pages 部署。
# 使用操作者现有 gh 登录；不把跨仓库凭据嵌入 App 或 Actions。
publish:
	@test -z "$(RELEASE_UPDATE_ACCEPTANCE_ID)" || { \
		echo "error: an acceptance build cannot be published to $(RELEASE_CHANNEL)" >&2; \
		exit 1; \
	}
	python3 scripts/publish-release.py --channel "$(RELEASE_CHANNEL)" \
		$(if $(RELEASE_BETA_FOLLOWUP),--beta-followup "$(RELEASE_BETA_FOLLOWUP)" )"$(RELEASE_TAG)"

# 一键重启：先完整构建并签名新版本，成功后才让旧实例完成网络回滚并退出。
# 构建目录中的进程紧接着执行无 UI 的原子安装，然后只启动
# /Applications 中的最终版本。外网验收必须放在新事务提交之后，
# 不得在旧实例退出与新实例启动之间扩大断网窗口。
# 构建失败不得影响正在运行的旧实例。
# 构建前拒绝回退已装 Debug 里当前 HEAD 没有的提交；构建耗时较长，
# 安装前再查一次，挡住构建期间其他工作区装上的 Debug。
restart:
	@if [[ "$${CI:-}" == "true" || "$${GITHUB_ACTIONS:-}" == "true" || "$${CINDY_AUTOMATION:-}" == "1" ]]; then \
		echo "refusing make restart in an automated environment; use make app for a non-installing build" >&2; \
		exit 1; \
	fi
	@bash scripts/check-debug-rollback.sh
	@$(MAKE) app DEBUG_BUILD_VERSION=$(DEBUG_BUILD_VERSION)
	@bash scripts/check-debug-rollback.sh
	@bash scripts/restart-macos-app.sh "$(BUILD_DIR_ABS)/XDial Debug.app" \
		"$(MACOS_APP_LAUNCHER_ABS)"

inspector:
	@mkdir -p $(BUILD_DIR)
	swiftc -O tools/inspector.swift -o $(BUILD_DIR)/xdial-inspector

.PHONY: test-profile-document-bridge
test-profile-document-bridge: $(MACOS_LIBBOX_BINARY)
	swiftc -target arm64-apple-macos15.0 \
		-F $(BUILD_DIR)/frameworks/macos/Libbox.xcframework/macos-arm64_x86_64 \
		-framework Libbox -framework Foundation -framework Security \
		-framework SystemConfiguration -framework IOKit -framework Network \
		-lresolv -lz -lc++ macos/Shared/JSONValue.swift \
		apple/Home/ScenarioSelectionPolicy.swift macos/Sources/XDial/Models.swift tools/profile-document-check.swift \
		-o $(BUILD_DIR)/profile-document-check
	$(BUILD_DIR)/profile-document-check docs/examples/profile-next-company.json

# 把 core/libbox(sslcon + gVisor + sing-box,进程内 tvOS 引擎)编译成
# Swift 可直接 import 的 xcframework。需要 SagerNet fork 的 gomobile/gobind:
#   go install github.com/sagernet/gomobile/cmd/gomobile@latest
#   go install github.com/sagernet/gomobile/cmd/gobind@latest
check-mobile-libbox-deps: $(PATCHED_WORKFILE)
	@deps="$$(GOOS=ios GOARCH=arm64 CGO_ENABLED=1 $(PATCHED_GO_ENV) go list -deps -tags '$(MOBILE_LIBBOX_TAGS)' ./core/libbox)" || exit 1; \
	if ! printf '%s\n' "$$deps" | grep -Eq '^github\.com/sagernet/sing-box/protocol/tailscale$$'; then \
		echo 'error: mobile Libbox is missing the sing-box Tailscale endpoint'; exit 1; \
	fi; \
	if ! printf '%s\n' "$$deps" | grep -Eq '^github\.com/sagernet/tailscale(/|$$)'; then \
		echo 'error: mobile Libbox is missing the Tailscale data plane'; exit 1; \
	fi; \
	if ! printf '%s\n' "$$deps" | grep -Eq '^github\.com/metacubex/utls$$'; then \
		echo 'error: mobile Libbox is missing uTLS client fingerprint support'; exit 1; \
	fi; \
	if printf '%s\n' "$$deps" | grep -Eq '^github\.com/pkg/sftp$$'; then \
		echo 'error: mobile Libbox links the Tailscale SSH server (SFTP disk-space API needs a privacy-manifest reason); build with xdial_omit_tailssh'; exit 1; \
	fi

libbox-xcframework: check-mobile-libbox-deps
	@mkdir -p $(BUILD_DIR)
	rm -rf $(BUILD_DIR)/Libbox.xcframework
	PATH="$(PATH):$(GOBIN)" $(PATCHED_GO_ENV) gomobile bind -tags '$(MOBILE_LIBBOX_TAGS)' -target=tvos -o $(BUILD_DIR)/Libbox.xcframework ./core/libbox
	@if find $(BUILD_DIR)/Libbox.xcframework -type f -name Libbox -exec strings {} \; | grep -Fq 'gVisor is not included in this build'; then \
		echo 'error: Libbox was built without the gVisor data stack'; exit 1; \
	fi
	@if find $(BUILD_DIR)/Libbox.xcframework -type f -name Libbox -exec strings {} \; | grep -Fq 'uTLS is not included in this build'; then \
		echo 'error: Libbox was built without uTLS client fingerprint support'; exit 1; \
	fi
	python3 scripts/build-shared-libbox.py $(BUILD_DIR)/Libbox.xcframework $(BUILD_DIR)/shared/tvos/Libbox.xcframework

# iOS 使用独立 XCFramework，避免 iOS/tvOS slice 互相覆盖。
libbox-ios-xcframework: check-mobile-libbox-deps
	@mkdir -p $(BUILD_DIR)/frameworks/ios
	rm -rf $(BUILD_DIR)/frameworks/ios/Libbox.xcframework
	PATH="$(PATH):$(GOBIN)" $(PATCHED_GO_ENV) gomobile bind -tags '$(MOBILE_LIBBOX_TAGS)' -target=ios -o $(BUILD_DIR)/frameworks/ios/Libbox.xcframework ./core/libbox
	@if find $(BUILD_DIR)/frameworks/ios/Libbox.xcframework -type f -name Libbox -exec strings {} \; | grep -Fq 'gVisor is not included in this build'; then \
		echo 'error: Libbox was built without the gVisor data stack'; exit 1; \
	fi
	@if find $(BUILD_DIR)/frameworks/ios/Libbox.xcframework -type f -name Libbox -exec strings {} \; | grep -Fq 'uTLS is not included in this build'; then \
		echo 'error: Libbox was built without uTLS client fingerprint support'; exit 1; \
	fi
	python3 scripts/build-shared-libbox.py $(BUILD_DIR)/frameworks/ios/Libbox.xcframework $(BUILD_DIR)/shared/ios/Libbox.xcframework

# macOS Transparent Proxy 与移动端复用同一个进程内 Libbox 数据面。用文件依赖保证
# core 变化后桌面构建不会继续链接旧 XCFramework。
libbox-macos-xcframework: $(BUILD_DIR)/shared/macos/Libbox.xcframework/Info.plist

$(BUILD_DIR)/shared/macos/Libbox.xcframework/Info.plist: $(MACOS_LIBBOX_BINARY) scripts/build-shared-libbox.py
	python3 scripts/build-shared-libbox.py $(MACOS_LIBBOX_FRAMEWORK) $(BUILD_DIR)/shared/macos/Libbox.xcframework

$(MACOS_LIBBOX_BINARY): $(LIBBOX_GO_SOURCES) go.mod go.sum Makefile $(PATCHED_WORKFILE)
	$(MAKE) check-mobile-libbox-deps
	@mkdir -p $(BUILD_DIR)/frameworks/macos
	rm -rf $(MACOS_LIBBOX_FRAMEWORK) \
		$(BUILD_DIR)/macos-amd64 \
		$(BUILD_DIR)/macos-arm64
	PATH="$(PATH):$(GOBIN)" $(PATCHED_GO_ENV) gomobile bind -tags '$(MOBILE_LIBBOX_TAGS)' -target=macos -o $(MACOS_LIBBOX_FRAMEWORK) ./core/libbox
	@if find $(MACOS_LIBBOX_FRAMEWORK) -type f -name Libbox -exec strings {} \; | grep -Fq 'gVisor is not included in this build'; then \
		echo 'error: Libbox was built without the gVisor data stack'; exit 1; \
	fi
	@if find $(MACOS_LIBBOX_FRAMEWORK) -type f -name Libbox -exec strings {} \; | grep -Fq 'uTLS is not included in this build'; then \
		echo 'error: Libbox was built without uTLS client fingerprint support'; exit 1; \
	fi

$(SING_BOX_TEST_BINARY): Makefile $(PATCHED_WORKFILE)
	@mkdir -p $(dir $(SING_BOX_TEST_BINARY))
	$(PATCHED_GO_ENV) go build -tags 'with_gvisor,with_utls,with_clash_api,with_tailscale' \
		-o $(SING_BOX_TEST_BINARY) github.com/sagernet/sing-box/cmd/sing-box

sing-box-test-validator: $(SING_BOX_TEST_BINARY)

# 构建 tvOS app(appletv/ 下的 xcodegen 工程,双 target:app + NE 扩展)。
# 依赖 libbox-xcframework 先产出 build/Libbox.xcframework(project.yml 引用路径)。
# 只编 Simulator,真机需要签名和账号(暂未到位)。需要 xcodegen:
#   brew install xcodegen
appletv: libbox-xcframework
	@command -v xcodegen >/dev/null 2>&1 || { echo "error: xcodegen not found. Install it with: brew install xcodegen"; exit 1; }
	cd appletv && xcodegen generate
	cd appletv && xcodebuild -project XDialTV.xcodeproj -scheme XDialTV -sdk appletvsimulator -configuration Debug CODE_SIGNING_ALLOWED=NO build

# 构建 iOS App + Packet Tunnel Extension。模拟器走 FakeTunnel，真机由 Xcode 自动签名。
ios: libbox-ios-xcframework
	@command -v xcodegen >/dev/null 2>&1 || { echo "error: xcodegen not found. Install it with: brew install xcodegen"; exit 1; }
	cd ios && xcodegen generate
	xcodebuild -project ios/XDialIOS.xcodeproj -scheme XDialIOS -sdk iphonesimulator -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath $(BUILD_DIR)/ios CODE_SIGNING_ALLOWED=NO build

clean:
	rm -rf $(BUILD_DIR)

FORCE_PATCHED_GO:
