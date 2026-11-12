#!/usr/bin/env ruby
# Adds the W5-NOTIFY-PUSH notification journey files to the ChapterFlowUITests
# target (Notification Settings read the nested settings block; the inbox pages
# to its end through Load More).
#
# The UI-test target references its sources explicitly (it is not a
# file-system-synchronized group), so a new test file is invisible to
# `xcodebuild` until it is registered here. Hand-editing project.pbxproj is
# forbidden; this uses the `xcodeproj` gem, matching the other scripts in this
# directory.
#
# Idempotent: running it twice adds nothing the second time.
#
# Usage: ruby scripts/add_w5_notify_uitest_files.rb

require 'xcodeproj'

WORKTREE_ROOT = File.expand_path('..', __dir__)
PROJECT_PATH  = File.join(WORKTREE_ROOT, 'ChapterFlow.xcodeproj')

# Paths are relative to the ChapterFlowUITests group.
FILES = [
  'Journeys/JourneyRobot+Notifications.swift',
  'Journeys/NotificationsJourneyTests.swift'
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
