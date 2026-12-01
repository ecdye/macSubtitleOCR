//
// Version.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

/// The version this binary was built as. The release and nightly workflows replace `dev` with the tag
/// or `nightly-<commit>` before building, so a local build reports `dev`.
let buildVersion = "dev"

/// The version `--version` prints, noting an FFmpeg build so the two release binaries can be told apart.
var versionDescription: String {
    #if FFMPEG
    "\(buildVersion) (FFmpeg)"
    #else
    buildVersion
    #endif
}
