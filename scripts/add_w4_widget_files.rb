#!/usr/bin/env ruby
# Adds the wave-4 W4-WIDGETS-INTENTS source files to the ChapterflowWidgets
# target in ChapterFlow.xcodeproj, using the xcodeproj gem. Pattern:
# scripts/add_share_action_extensions.rb and scripts/add_extension_payload_resolver.rb.
#
# Why a script: the ChapterflowWidgets group is NOT file-system synchronized
# (unlike the app target's), so a new widget source compiles only once a file
# reference and a Sources-phase row exist for it. project.pbxproj is never
# edited by hand, and the wave integrator re-runs this script on the merged head
# instead of hand-merging the project file.
#
# Files (one row each in WIDGET_FILES; a later stage adds its own row):
# - SharedExtensionKit/WidgetSnapshotOwnership.swift: the WP-ID-01B owner rule
#   the widget timelines read the App Group through. Compiled by the widget
#   target ONLY: the Share and Action extensions do not read the snapshot.
# - ChapterflowWidgets/WidgetDesignTokens.swift (stage 3, CL-102): the widget
#   target's one token-definition site (adaptive accent, flame, radii, spacing,
#   text-style fonts), the single file scripts/design-lint.sh exempts there.
#
# Guardrails:
# - Uses ONLY the xcodeproj gem; never edits project.pbxproj by hand.
# - Idempotent: an existing file reference or Sources-phase row is reused, so a
#   second run changes nothing (it prints "unchanged" and does not save).
# - Links nothing: the widget compiles these sources directly and never links
#   Packages/* (RF4).
# - Refuses to guess: a missing group, sibling or target aborts before saving,
#   and after saving every file must be compiled by exactly its listed targets.
#
# Usage:
#   ruby scripts/add_w4_widget_files.rb
#   xcodebuild -list -project ChapterFlow.xcodeproj    # still 7 targets

require 'xcodeproj'

PROJECT_PATH = File.expand_path('../ChapterFlow.xcodeproj', __dir__)

# group:   the Xcode group (and directory) the file lives in.
# sibling: a file already in that group, proving it is the right one.
# targets: every target that must compile the file — and the only ones that may.
WIDGET_FILES = [
  {
    group: 'SharedExtensionKit',
    name: 'WidgetSnapshotOwnership.swift',
    sibling: 'ExtensionTokenCheck.swift',
    targets: %w[ChapterflowWidgets],
  },
  {
    group: 'ChapterflowWidgets',
    name: 'WidgetDesignTokens.swift',
    sibling: 'WidgetDataReader.swift',
    targets: %w[ChapterflowWidgets],
  },
].freeze

WIDGET_FILES.each do |file|
  path = File.expand_path("../#{file[:group]}/#{file[:name]}", __dir__)
  abort("ERROR: #{file[:group]}/#{file[:name]} does not exist") unless File.exist?(path)
end

puts "Opening #{PROJECT_PATH}…"
proj = Xcodeproj::Project.open(PROJECT_PATH)
changed = false

WIDGET_FILES.each do |file|
  group = proj.main_group.find_subpath(file[:group], false)
  abort("ERROR: group '#{file[:group]}' not found") unless group
  abort("ERROR: '#{file[:sibling]}' not found in group '#{file[:group]}'") unless
    group.files.any? { |f| f.path == file[:sibling] }

  file_ref = group.files.find { |f| f.path == file[:name] }
  if file_ref
    puts "  file reference '#{file[:name]}' already exists — reusing it."
  else
    file_ref = group.new_file(file[:name])
    changed = true
    puts "  added file reference '#{file[:name]}' to group '#{file[:group]}'."
  end

  file[:targets].each do |name|
    target = proj.targets.find { |t| t.name == name }
    abort("ERROR: target '#{name}' not found") unless target

    phase = target.source_build_phase
    if phase.files_references.include?(file_ref)
      puts "  '#{name}' already compiles #{file[:name]}."
    else
      phase.add_file_reference(file_ref)
      changed = true
      puts "  '#{name}' now compiles #{file[:name]}."
    end
  end
end

if changed
  proj.save
  puts "\nProject saved."
else
  puts "\nNothing to add: project unchanged."
end

# ── Validate (always, including on a no-op run) ──────────────────────────────
check = Xcodeproj::Project.open(PROJECT_PATH)
WIDGET_FILES.each do |file|
  check.targets.each do |t|
    next unless t.respond_to?(:source_build_phase)

    rows = t.source_build_phase.files_references.count { |r| r&.path == file[:name] }
    expected = file[:targets].include?(t.name) ? 1 : 0
    next if rows == expected

    abort("  ✗ ERROR: '#{t.name}' compiles #{file[:name]} #{rows} time(s); expected #{expected}")
  end
  puts "  ✓ #{file[:name]} is compiled by exactly: #{file[:targets].join(', ')}"
end
puts "\nDone. #{check.targets.count} targets: #{check.targets.map(&:name).join(', ')}"
