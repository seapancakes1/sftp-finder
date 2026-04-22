// swift-tools-version: 5.9
import PackageDescription

// CLibcurl: single product that wraps libcurl for Swift.
//
// Pragmatic v1: link against macOS's system /usr/lib/libcurl.4.dylib.
// The C target `CLibcurl` exposes both typed setopt wrappers (libcurl's
// variadic curl_easy_setopt can't be called from Swift) and — via transitive
// include of <curl/curl.h> in the umbrella header — all the CURL types and
// CURLOPT_* constants.
//
// TODO (Phase 6c+): swap to vendored xcframework (greatfire/curl-apple —
// libcurl 8.19.0, OpenSSL, auto-maintained). One-file change to this
// Package.swift; the Swift wrappers in MoorCore/Services/Curl/ don't care
// where libcurl comes from.
let package = Package(
    name: "CLibcurl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CLibcurl", targets: ["CLibcurl"])
    ],
    targets: [
        .target(
            name: "CLibcurl",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("curl")
            ]
        )
    ]
)
