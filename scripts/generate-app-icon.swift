#!/usr/bin/env swift
//
// generate-app-icon.swift — ChapterFlow app-icon generator
// (WP-DS-00 deliverable 9).
//
// The ratified v1 mark (OD-24). The owner may replace it with a commissioned
// icon before W9; until then this script regenerates it. Renders a flat 1024×1024 icon:
// a brand-accent field with a centered white open-book glyph (two rounded-corner
// page shapes meeting at a spine). Produces the three iOS-18 appearance slots:
//   icon-any.png     any-appearance (accent field, white glyph)
//   icon-dark.png    dark appearance (deeper accent field, white glyph)
//   icon-tinted.png  tinted appearance (grayscale mark for system tinting)
//
// Run:  swift scripts/generate-app-icon.swift
// Writes into ChapterFlow/Assets.xcassets/AppIcon.appiconset/.
//
// Every icon is written as an opaque RGB PNG (colour type 2, no alpha channel,
// no tRNS chunk): the App Store rejects an app icon with an alpha channel
// (ITMS-90717). The drawing context has no alpha channel, so a regenerated icon
// cannot bring one back (scripts/tests/test_ci_binary_hygiene.py AppIconTests).
//
// Uses CoreGraphics and ImageIO only (macOS build tooling), no external assets.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let side = 1024
let outputDir = "ChapterFlow/Assets.xcassets/AppIcon.appiconset"

// Brand accent = Color(red: 0.18, green: 0.40, blue: 0.82) (see Color+CF.swift).
let accent = CGColor(red: 0.18, green: 0.40, blue: 0.82, alpha: 1)
// Dark appearance: accent desaturated/darkened one step (spec §Color roles).
let accentDark = CGColor(red: 0.13, green: 0.29, blue: 0.60, alpha: 1)
// Tinted appearance: near-black field so the system applies the user's tint.
let tintedField = CGColor(red: 0.10, green: 0.10, blue: 0.11, alpha: 1)
let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

/// Draws one rounded-corner page as a tilted rounded rectangle.
func addPage(_ ctx: CGContext, center: CGPoint, size: CGSize, radius: CGFloat, angle: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: angle)
    let rect = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(path)
    ctx.restoreGState()
}

func renderIcon(field: CGColor, glyph: CGColor, to filename: String) {
    guard let ctx = CGContext(
        data: nil,
        width: side,
        height: side,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        // No alpha channel: the icon is opaque by construction.
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else {
        fputs("failed to create CGContext\n", stderr)
        exit(1)
    }

    // Field.
    ctx.setFillColor(field)
    ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))

    // Open-book glyph: two mirrored rounded-rect pages tilted toward the spine.
    let cx = CGFloat(side) / 2
    let cy = CGFloat(side) / 2
    let pageSize = CGSize(width: 300, height: 430)
    let radius: CGFloat = 34
    let tilt: CGFloat = 0.14   // ~8°
    let offsetX: CGFloat = 168 // half-gap between the two page centers
    let lift: CGFloat = 18     // pages sit slightly above optical center

    ctx.setFillColor(glyph)
    addPage(ctx, center: CGPoint(x: cx - offsetX, y: cy + lift), size: pageSize, radius: radius, angle: tilt)
    addPage(ctx, center: CGPoint(x: cx + offsetX, y: cy + lift), size: pageSize, radius: radius, angle: -tilt)
    ctx.fillPath()

    // Spine: a thin field-colored gap so the two pages read as an open book.
    ctx.setFillColor(field)
    let spine = CGRect(x: cx - 12, y: cy - pageSize.height / 2 + lift - 6, width: 24, height: pageSize.height + 12)
    ctx.fill(spine)

    guard let image = ctx.makeImage() else {
        fputs("failed to make image\n", stderr)
        exit(1)
    }
    let url = URL(fileURLWithPath: "\(outputDir)/\(filename)")
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else {
        fputs("failed to create PNG destination for \(filename)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        fputs("failed to write \(filename)\n", stderr)
        exit(1)
    }
    print("wrote \(url.path)")
}

renderIcon(field: accent, glyph: white, to: "icon-any.png")
renderIcon(field: accentDark, glyph: white, to: "icon-dark.png")
renderIcon(field: tintedField, glyph: white, to: "icon-tinted.png")
print("done")
