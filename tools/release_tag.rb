#!/usr/bin/env ruby
# frozen_string_literal: true

# The release-tag guard and tag-on-merge planner (spec 13 §4a, tebako#1248).
#
#   ruby tools/release_tag.rb guard <tag> [--recipe PATH]
#   ruby tools/release_tag.rb line <tag> [--recipe PATH]
#   ruby tools/release_tag.rb flavor <tag> [--recipe PATH]
#   ruby tools/release_tag.rb next <line>
#   ruby tools/release_tag.rb dry-run <old-recipe> <new-recipe>
#   ruby tools/release_tag.rb plan <old-recipe> <new-recipe> [--github-output]
#   ruby tools/release_tag.rb self-test
#
# guard/line/flavor refuse every shape outside v<line>[-<N>] (N >= 2) and every
# tag whose LINE matches zero flavors or two same-identity flavors, naming the
# tag and the broken rule. dry-run is the pull-request proof: it prints the
# tag a monitor merge WOULD mint and pushes nothing. plan is the push-to-main
# arithmetic: only recipe version fields (flavors.*.upstream) moving mint a
# tag; a tools-pin roll mints nothing.

$LOAD_PATH.unshift(File.expand_path("lib", __dir__))
require "release_tag"

def fail_named(message)
  warn "::error::#{message}"
  exit 1
end

def git_lines(*args)
  output = IO.popen(["git", *args], err: [:child, :out], &:read)
  unless $?.success?
    raise ReleaseTag::RecipeError, "NAMED FAILURE: git #{args.join(' ')} failed: #{output.strip}"
  end

  output.lines.map(&:strip).reject(&:empty?)
end

def take_recipe_option(args)
  recipe = "Tebakofile"
  return [args, recipe] unless args.include?("--recipe")

  index = args.index("--recipe")
  recipe = args[index + 1] or fail_named("--recipe needs a path")
  args = args.dup
  args.slice!(index, 2)
  [args, recipe]
end

begin
  command = ARGV.shift
  args = ARGV.dup
  github_output = args.delete("--github-output")
  args, recipe_path = take_recipe_option(args)

  case command
  when "guard"
    tag = args.fetch(0) { fail_named("usage: release_tag.rb guard <tag>") }
    parsed, names = ReleaseTag.guard(ReleaseTag.load_recipe(recipe_path), tag)
    puts "tag #{parsed.name}: line #{parsed.line} ok — maps to flavor(s) #{names.join(', ')} (spec 13 §4a)"
  when "line"
    tag = args.fetch(0) { fail_named("usage: release_tag.rb line <tag>") }
    parsed, _names = ReleaseTag.guard(ReleaseTag.load_recipe(recipe_path), tag)
    puts parsed.line
  when "flavor"
    tag = args.fetch(0) { fail_named("usage: release_tag.rb flavor <tag>") }
    puts ReleaseTag.flavor_for_tag(ReleaseTag.load_recipe(recipe_path), tag)
  when "next"
    line = args.fetch(0) { fail_named("usage: release_tag.rb next <line>") }
    puts ReleaseTag.next_tag(line, git_lines("tag", "-l"))
  when "dry-run"
    old_path = args.fetch(0) { fail_named("usage: release_tag.rb dry-run <old-recipe> <new-recipe>") }
    new_path = args.fetch(1, recipe_path)
    old_recipe = ReleaseTag.load_recipe(old_path)
    new_recipe = ReleaseTag.load_recipe(new_path)
    tags = git_lines("tag", "-l")
    puts "release tag dry run (spec 13 §4a) — a pull-request run pushes nothing"
    ReleaseTag.recipe_lines(new_recipe).group_by { |_flavor, line| line }.each do |line, pairs|
      would = ReleaseTag.next_tag(line, tags)
      parsed, names = ReleaseTag.guard(new_recipe, would)
      puts "line #{line} (flavors: #{pairs.map(&:first).join(', ')}) → would mint #{parsed.name}; " \
           "guard ok — maps to #{names.join(', ')}"
    end
    changed = ReleaseTag.changed_flavors(old_recipe, new_recipe)
    if changed.empty?
      puts "version fields moved in this change: none — a merge would mint no tag " \
           "(a tools-pin roll changes tooling, not a release)"
    else
      plan = ReleaseTag.mint_plan(old_recipe, new_recipe, tags, head_tags: [])
      puts "version fields moved in this change (#{changed.join(', ')}): " \
           "a merge would mint #{plan.map(&:tag).join(' ')}"
    end
  when "plan"
    old_path = args.fetch(0) { fail_named("usage: release_tag.rb plan <old-recipe> <new-recipe>") }
    new_path = args.fetch(1, recipe_path)
    old_recipe = ReleaseTag.load_recipe(old_path)
    new_recipe = ReleaseTag.load_recipe(new_path)
    note = github_output ? method(:warn) : method(:puts)
    changed = ReleaseTag.changed_flavors(old_recipe, new_recipe)
    tags = []
    if changed.empty?
      note.call("no recipe version fields moved — no tag minted " \
                "(a tools-pin roll changes tooling, not a release; spec 13 §4a)")
    else
      existing = git_lines("tag", "-l")
      head_tags = git_lines("tag", "--points-at", "HEAD")
      plan = ReleaseTag.mint_plan(old_recipe, new_recipe, existing, head_tags: head_tags)
      if plan.empty?
        note.call("version fields moved (#{changed.join(', ')}) but HEAD already carries a release tag " \
                  "for the line(s) — idempotent no-op (spec 13 §4a)")
      else
        sha = git_lines("rev-parse", "HEAD").first
        plan.each do |mint|
          note.call("minting #{mint.tag} on #{sha} for line #{mint.line} " \
                    "(flavors: #{mint.flavors.join(', ')}) — spec 13 §4a")
        end
        tags = plan.map(&:tag)
      end
    end
    puts "tags=#{tags.join(' ')}" if github_output
  when "self-test"
    ReleaseTag.self_test
  else
    fail_named("unknown command #{command.inspect}; usage: release_tag.rb " \
               "guard|line|flavor|next|dry-run|plan|self-test")
  end
rescue ReleaseTag::TagError, ReleaseTag::MappingError, ReleaseTag::RecipeError => e
  fail_named(e.message)
end
