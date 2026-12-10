#!/usr/bin/env ruby
# Add the capture sources to the UI-test target without editing the project by hand.

require 'xcodeproj'

WORKTREE_ROOT = File.expand_path('../..', __dir__)
PROJECT_PATH  = File.join(WORKTREE_ROOT, 'ChapterFlow.xcodeproj')

# Paths are relative to the ChapterFlowUITests group.
FILES = [
  'Screenshots/AppStoreScreenshotTests.swift',
  'Screenshots/ScreenshotEnv.swift',
  'Screenshots/ScreenshotRobot.swift'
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

  disk_path = File.join(WORKTREE_ROOT, 'ChapterFlowUITests', relative_path)
  abort "ERROR: #{disk_path} does not exist." unless File.exist?(disk_path)

  file_ref = group.children.find { |c| c.path == file_name } || group.new_reference(file_name)
  next if target.source_build_phase.files_references.include?(file_ref)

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
