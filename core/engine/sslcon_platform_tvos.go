//go:build tvos

package engine

// gomobile -target=tvos compiles with GOOS=ios plus the tvos build tag.
// Apple TV is AC-powered over Ethernet/Wi-Fi, so it keeps the desktop DPD tier.
const isTVOSBuild = true
