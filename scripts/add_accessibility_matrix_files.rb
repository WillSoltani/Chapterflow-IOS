#!/usr/bin/env ruby
# Registers the WP-AX-02 accessibility-matrix sources with the ChapterFlowUITests
# target.
#
# ChapterFlowUITests is NOT a file-system-synchronized group (only the app target
# is), so a new file in ChapterFlowUITests/ is invisible to the build until it is
# referenced here. The project file is never hand-edited: this script is the only
# supported way to add to it.
#
# Idempotent — running it twice adds nothing the second time.
#
# Usage: ruby scripts/add_accessibility_matrix_files.rb

require 'xcodeproj'

WORKTREE_ROOT = File.expand_path('..', __dir__)
PROJECT_PATH  = File.join(WORKTREE_ROOT, 'ChapterFlow.xcodeproj')
GROUP_NAME    = 'Accessibility'

MATRIX_FILES = %w[
  AXNode.swift
  AccessibilityRules.swift
  AccessibilityLedger.swift
  AccessibilityMatrixTestCase.swift
  AccessibilityMatrixTests.swift
  AccessibilityRuleSelfTests.swift
  AccessibilityExactnessSelfTests.swift
  AccessibilityAccountMatrixTests.swift
  AccessibilityAuthNotificationsMatrixTests.swift
].freeze

proj = Xcodeproj::Project.open(PROJECT_PATH)

target = proj.targets.find { |t| t.name == 'ChapterFlowUITests' }
abort 'ERROR: ChapterFlowUITests target not found.' unless target

ui_tests_group = proj.main_group.children.find do |g|
  g.respond_to?(:path) && g.path == 'ChapterFlowUITests'
end
abort 'ERROR: ChapterFlowUITests group not found.' unless ui_tests_group

group = ui_tests_group.children.find do |g|
  g.respond_to?(:path) && g.path == GROUP_NAME
end
group ||= ui_tests_group.new_group(GROUP_NAME, GROUP_NAME)

existing = target.source_build_phase.files.map { |f| f.file_ref && f.file_ref.path }.compact

added = 0
MATRIX_FILES.each do |filename|
  on_disk = File.join(WORKTREE_ROOT, 'ChapterFlowUITests', GROUP_NAME, filename)
  abort "ERROR: #{on_disk} does not exist." unless File.exist?(on_disk)
  next if existing.include?(filename)

  ref = group.children.find { |c| c.respond_to?(:path) && c.path == filename }
  ref ||= group.new_file(filename)
  target.source_build_phase.add_file_reference(ref)
  added += 1
end

if added.zero?
  puts 'Accessibility matrix sources already registered; nothing to do.'
else
  proj.save
  puts "Registered #{added} accessibility-matrix source file(s) with ChapterFlowUITests."
end
