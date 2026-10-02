#!/usr/bin/env ruby
# Adds the W3-QUIZ-REVIEW honesty journey file to the ChapterFlowUITests target.
#
# The UI-test target references its sources explicitly (it is not a
# file-system-synchronized group), so a new test file is invisible to
# `xcodebuild` until it is registered here. Hand-editing project.pbxproj is
# forbidden; this uses the `xcodeproj` gem, matching the other scripts in this
# directory. (The app-side overlay, ChapterFlow/TestSupport/CFStubQuizReviewRoutes.swift,
# needs no entry: ChapterFlow/ is a PBXFileSystemSynchronizedRootGroup.)
#
# Idempotent: running it twice adds nothing the second time.
#
# Usage: ruby scripts/add_quiz_review_uitest_files.rb

require 'xcodeproj'

WORKTREE_ROOT = File.expand_path('..', __dir__)
PROJECT_PATH  = File.join(WORKTREE_ROOT, 'ChapterFlow.xcodeproj')

# Paths are relative to the ChapterFlowUITests group.
FILES = [
  'Journeys/QuizReviewHonestyJourneyTests.swift'
].freeze

proj = Xcodeproj::Project.open(PROJECT_PATH)

target = proj.targets.find { |t| t.name == 'ChapterFlowUITests' }
abort 'ERROR: ChapterFlowUITests target not found.' unless target

root_group = proj.main_group.children.find { |g| g.path == 'ChapterFlowUITests' }
abort 'ERROR: ChapterFlowUITests group not found.' unless root_group

added = 0
FILES.each do |relative_path|
  group_path, file_name = File.split(relative_path)
  group = root_group.children.find { |g| g.path == group_path } ||
          root_group.new_group(group_path, group_path)

  existing = group.children.find { |c| c.path == file_name }
  if existing
    puts "  already referenced: #{relative_path}"
    next
  end

  disk_path = File.join(WORKTREE_ROOT, 'ChapterFlowUITests', relative_path)
  abort "ERROR: #{disk_path} does not exist." unless File.exist?(disk_path)

  file_ref = group.new_reference(file_name)
  target.add_file_references([file_ref])
  puts "  added: #{relative_path}"
  added += 1
end

if added.zero?
  puts 'Nothing to do.'
else
  proj.save
  puts "Saved #{PROJECT_PATH} (#{added} file(s) added)."
end
