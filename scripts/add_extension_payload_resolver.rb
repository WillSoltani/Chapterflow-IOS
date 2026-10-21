#!/usr/bin/env ruby
# Adds SharedExtensionKit/ExtensionPayloadResolver.swift to BOTH extension
# targets (ShareExtension and ActionExtension) in ChapterFlow.xcodeproj, using
# the xcodeproj gem. Pattern: scripts/add_share_action_extensions.rb.
#
# Why both: SharedExtensionKit/Package.swift names its sources one by one
# because that directory is also the membership list of both extension
# targets. A kit file in the package but not in a target is tested by
# `swift test --package-path SharedExtensionKit` and never shipped
# (CR2-third-party-extensions-policy-06, CL-151).
#
# Guardrails:
# - Uses ONLY the xcodeproj gem; never edits project.pbxproj by hand.
# - Idempotent: an existing file reference or Sources-phase row is reused, so a
#   second run changes nothing.
# - Links nothing: the extensions compile the kit's sources directly and never
#   link Packages/* (RF4).
#
# Usage:
#   ruby scripts/add_extension_payload_resolver.rb
#   command grep -c "ExtensionPayloadResolver.swift" ChapterFlow.xcodeproj/project.pbxproj   # 6, as for ExtensionOutboxWriter.swift

require 'xcodeproj'

PROJECT_PATH   = File.expand_path('../ChapterFlow.xcodeproj', __dir__)
SHARED_KIT_DIR = 'SharedExtensionKit'
FILE_NAME      = 'ExtensionPayloadResolver.swift'
# The sibling the new file must sit beside, in the same group and phases.
SIBLING_NAME   = 'ExtensionOutboxWriter.swift'
TARGET_NAMES   = %w[ShareExtension ActionExtension].freeze

abort("ERROR: #{SHARED_KIT_DIR}/#{FILE_NAME} does not exist") unless
  File.exist?(File.expand_path("../#{SHARED_KIT_DIR}/#{FILE_NAME}", __dir__))

puts "Opening #{PROJECT_PATH}…"
proj = Xcodeproj::Project.open(PROJECT_PATH)

# ── 1. The kit group and the file reference ───────────────────────────────────
kit_group = proj.main_group.find_subpath(SHARED_KIT_DIR, false)
abort("ERROR: group '#{SHARED_KIT_DIR}' not found") unless kit_group
abort("ERROR: '#{SIBLING_NAME}' not found in group '#{SHARED_KIT_DIR}'") unless
  kit_group.files.any? { |f| f.path == SIBLING_NAME }

file_ref = kit_group.files.find { |f| f.path == FILE_NAME }
if file_ref
  puts "  file reference '#{FILE_NAME}' already exists — reusing it."
else
  file_ref = kit_group.new_file(FILE_NAME)
  puts "  added file reference '#{FILE_NAME}' to group '#{SHARED_KIT_DIR}'."
end

# ── 2. Both extension targets' Sources phases ─────────────────────────────────
TARGET_NAMES.each do |name|
  target = proj.targets.find { |t| t.name == name }
  abort("ERROR: target '#{name}' not found") unless target

  phase = target.source_build_phase
  unless phase.files_references.include?(kit_group.files.find { |f| f.path == SIBLING_NAME })
    abort("ERROR: target '#{name}' does not compile #{SIBLING_NAME}; refusing to guess its kit membership")
  end

  if phase.files_references.include?(file_ref)
    puts "  '#{name}' already compiles #{FILE_NAME}."
  else
    phase.add_file_reference(file_ref)
    puts "  '#{name}' now compiles #{FILE_NAME}."
  end
end

proj.save
puts "\nProject saved."

# ── 3. Validate ───────────────────────────────────────────────────────────────
check = Xcodeproj::Project.open(PROJECT_PATH)
TARGET_NAMES.each do |name|
  target = check.targets.find { |t| t.name == name }
  compiled = target.source_build_phase.files_references.map { |r| r&.path }
  [FILE_NAME, SIBLING_NAME].each do |f|
    abort("  ✗ ERROR: '#{name}' does not compile #{f} after save!") unless compiled.include?(f)
  end
  puts "  ✓ #{name} compiles #{FILE_NAME} beside #{SIBLING_NAME}"
end
others = check.targets.reject { |t| TARGET_NAMES.include?(t.name) }
others.each do |t|
  next unless t.respond_to?(:source_build_phase)

  if t.source_build_phase.files_references.any? { |r| r&.path == FILE_NAME }
    abort("  ✗ ERROR: '#{t.name}' compiles #{FILE_NAME}; only the extensions may")
  end
end
puts "\nDone. Targets: #{check.targets.map(&:name).join(', ')}"
