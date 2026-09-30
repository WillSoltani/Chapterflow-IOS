#!/usr/bin/env ruby
# Adds the WP-ENGAGE-02 profile-engagement journey file to ChapterFlowUITests.
#
# The UI-test target references its sources explicitly (it is not a
# file-system-synchronized group), so a new test file is invisible to
# `xcodebuild` until it is registered here. Hand-editing project.pbxproj is
# forbidden; this uses the `xcodeproj` gem, matching the other scripts here.
#
# Idempotent: running it twice adds nothing the second time.
#
# Usage: ruby scripts/add_engage02_uitest_files.rb

require 'xcodeproj'

WORKTREE_ROOT = File.expand_path('..', __dir__)
PROJECT_PATH  = File.join(WORKTREE_ROOT, 'ChapterFlow.xcodeproj')

# Paths are relative to the ChapterFlowUITests group.
FILES = [
  'Journeys/ProfileEngagementJourneyTests.swift'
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

  file_ref = group.new_reference(file_name)
  target.add_file_references([file_ref])
  added += 1
  puts "  added: #{relative_path}"
end

proj.save if added.positive?
puts added.positive? ? "Registered #{added} file(s)." : 'Nothing to do.'
