# frozen_string_literal: true

# The wrapper-factory release tag grammar (spec 13 §4a, tamatebako/tebako#1248):
# a release tag is `v<line>` (the line's first release) or `v<line>-<N>`
# (`<N>` ASCII digits, integer >= 2 — the first release carries no suffix).
# The executable oracle is `tpkg::versions::parse_release_tag` (tamatebako/tebako);
# this module asserts parity with it and owns the tag→flavor mapping and the
# tag-on-merge mint arithmetic.
#
# The mapping is flavor-aware (spec 13 §4a): a tag publishes exactly the
# flavor whose wrapper_tebako equals the tag's LINE — the serial is ignored
# for the mapping — and a line matching zero flavors, or matching two
# same-identity flavors, is a named refusal.

require "yaml"

module ReleaseTag
  class TagError < StandardError; end
  class MappingError < StandardError; end
  class RecipeError < StandardError; end

  Tag = Struct.new(:name, :line, :serial)
  Mint = Struct.new(:line, :tag, :flavors)

  module_function

  def line_shape?(value)
    return false unless value.is_a?(String)

    parts = value.split(".", -1)
    parts.length >= 2 && parts.all? { |part| part.match?(/\A[0-9]+\z/) }
  end

  def parse(tag)
    unless tag.is_a?(String) && tag.start_with?("v")
      raise TagError,
            "tag #{tag.inspect} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
            "the leading v is required"
    end

    bare = tag.delete_prefix("v")
    return Tag.new(tag, bare, nil) if line_shape?(bare) && !bare.include?("-")

    if bare.include?("-")
      head, _separator, tail = bare.rpartition("-")
      if head.include?("-")
        raise TagError,
              "tag #{tag} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
              "at most one serial, and the line is dash-free (got #{head.inspect} before the serial)"
      end
      unless line_shape?(head)
        raise TagError,
              "tag #{tag} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
              "the line must be dotted decimals with at least two components (got #{head.inspect})"
      end
      unless !tail.empty? && tail.match?(/\A[0-9]+\z/)
        raise TagError,
              "tag #{tag} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
              "the serial must be ASCII digits >= 2 (got #{tail.inspect})"
      end
      serial = tail.to_i
      if serial < 2
        raise TagError,
              "tag #{tag} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
              "the first release on a line carries no suffix (the serial must be >= 2, got #{tail})"
      end
      return Tag.new(tag, head, serial)
    end

    raise TagError,
          "tag #{tag} is not a v<line>[-<N>] release tag (spec 13 §4a): " \
          "the line must be dotted decimals with at least two components"
  end

  def line(tag)
    parse(tag).line
  end

  def load_recipe(path)
    data = YAML.load_file(path)
    unless data.is_a?(Hash) && data["flavors"].is_a?(Hash) && !data["flavors"].empty? &&
           data["runtime"].is_a?(Hash)
      raise RecipeError,
            "NAMED FAILURE: #{path} carries no flavors:/runtime: blocks — not a runtime recipe"
    end

    data
  rescue Psych::SyntaxError => e
    raise RecipeError, "NAMED FAILURE: #{path} is not valid YAML: #{e.message}"
  end

  def tools_release_line(recipe)
    release = recipe.dig("tools", "release")
    return nil unless release.is_a?(String)

    line = release.delete_prefix("v")
    line_shape?(line) ? line : nil
  end

  def recipe_lines(recipe)
    flavors = recipe.fetch("flavors")
    shared = recipe.dig("runtime", "wrapper_tebako")
    fallback = tools_release_line(recipe)
    flavors.each_with_object({}) do |(name, block), map|
      unless block.is_a?(Hash)
        raise RecipeError, "NAMED FAILURE: flavors.#{name} is not a map"
      end

      line = block["wrapper_tebako"] || shared || fallback
      unless line_shape?(line)
        raise RecipeError,
              "NAMED FAILURE: flavor #{name} carries no valid wrapper line " \
              "(flavors.#{name}.wrapper_tebako, runtime.wrapper_tebako, or tools.release; got #{line.inspect})"
      end
      map[name] = line
    end
  end

  def flavors_for_line(recipe, line, tag: nil)
    lines = recipe_lines(recipe)
    names = lines.select { |_name, wrapper_line| wrapper_line == line }.keys
    prefix = tag ? "tag #{tag}: " : ""
    if names.empty?
      known = lines.map { |name, wrapper_line| "#{name}=#{wrapper_line}" }.join(", ")
      raise MappingError,
            "#{prefix}line #{line} matches no flavor's wrapper line (Tebakofile: #{known})"
    end

    groups = names.group_by do |name|
      block = recipe.fetch("flavors").fetch(name)
      [block["implementation"], block["language_version"]]
    end
    collide = groups.values.find { |group| group.length > 1 }
    if collide
      raise MappingError,
            "#{prefix}line #{line} matches BOTH flavors' wrapper lines (#{collide.join(', ')}) — " \
            "two same-identity flavors on one line is the mode-line mapping collision (spec 13 §4a)"
    end
    names
  end

  def guard(recipe, tag)
    parsed = parse(tag)
    names = flavors_for_line(recipe, parsed.line, tag: tag)
    [parsed, names]
  end

  def flavor_for_tag(recipe, tag)
    parsed, names = guard(recipe, tag)
    if names.length != 1
      raise MappingError,
            "tag #{tag}: line #{parsed.line} matches multiple flavors (#{names.join(', ')}) — " \
            "the flavor select needs exactly one (spec 13 §4a)"
    end
    names.first
  end

  def next_tag(line, existing_tags)
    unless line_shape?(line)
      raise TagError,
            "line #{line.inspect} is not a dotted-decimal tebako line with at least two components (spec 13 §4a)"
    end

    relevant = existing_tags.select do |tag|
      tag == "v#{line}" || tag.start_with?("v#{line}-")
    end
    return "v#{line}" if relevant.empty?

    serials = relevant.map do |tag|
      parsed = parse(tag)
      unless parsed.line == line
        raise TagError,
              "existing tag #{tag} carries line #{parsed.line}, not #{line} — " \
              "the tag set for line #{line} is ambiguous (spec 13 §4a)"
      end
      parsed.serial || 1
    end
    "v#{line}-#{serials.max + 1}"
  end

  def changed_flavors(old_recipe, new_recipe)
    old_flavors = old_recipe["flavors"].is_a?(Hash) ? old_recipe["flavors"] : {}
    new_flavors = new_recipe["flavors"].is_a?(Hash) ? new_recipe["flavors"] : {}
    new_flavors.keys.select do |name|
      old_block = old_flavors[name].is_a?(Hash) ? old_flavors[name] : {}
      new_block = new_flavors[name].is_a?(Hash) ? new_flavors[name] : {}
      old_block["upstream"] != new_block["upstream"]
    end
  end

  def tag_on_line?(tag, line)
    parsed = parse(tag)
    parsed.line == line
  rescue TagError
    false
  end

  def mint_plan(old_recipe, new_recipe, existing_tags, head_tags: [])
    changed = changed_flavors(old_recipe, new_recipe)
    return [] if changed.empty?

    lines = recipe_lines(new_recipe)
    target_lines = changed.map { |name| lines.fetch(name) }.uniq
    target_lines.each_with_object([]) do |line, minted|
      flavors = flavors_for_line(new_recipe, line)
      next if head_tags.any? { |tag| tag_on_line?(tag, line) }

      tag = next_tag(line, existing_tags)
      guard(new_recipe, tag)
      minted << Mint.new(line, tag, flavors)
    end
  end

  def publishable_lines(recipe)
    recipe_lines(recipe).values.uniq.map do |line|
      [line, flavors_for_line(recipe, line), next_tag(line, [])]
    end
  end

  def self_test
    cases = 0
    check = lambda do |condition, message|
      raise "self-test failed: #{message}" unless condition

      cases += 1
    end

    accepted = { "v2.8.103" => ["2.8.103", nil], "v2.8.103-2" => ["2.8.103", 2],
                 "v2.8.103-17" => ["2.8.103", 17], "v2.8" => ["2.8", nil] }
    accepted.each do |tag, (line, serial)|
      parsed = parse(tag)
      check.call(parsed.line == line && parsed.serial == serial, "#{tag} parses as #{parsed.inspect}")
    end
    %w[v2.8.103-1 v2.8.103-0 v2.8.103-a v0.17.0-rc1 v2.8.103-2-1 v2 v2.8.103-rc.1
       2.8.103 v2.8.103-].each do |tag|
      refused = false
      begin
        parse(tag)
      rescue TagError => e
        refused = e.message.include?(tag)
      end
      check.call(refused, "#{tag} is refused by name")
    end
    check.call(next_tag("2.8.103", []) == "v2.8.103", "first release is the plain tag")
    check.call(next_tag("2.8.103", ["v2.8.103"]) == "v2.8.103-2", "second release is -2")
    check.call(next_tag("2.8.103", %w[v2.8.103 v2.8.103-2]) == "v2.8.103-3", "next serial is max+1")

    recipe = {
      "runtime" => { "wrapper_tebako" => "2.8.103" },
      "flavors" => {
        "native" => { "implementation" => "truffleruby", "language_version" => "3.4",
                      "upstream" => { "version" => "34.0.1" } },
        "jvm" => { "implementation" => "truffleruby", "language_version" => "3.4",
                   "wrapper_tebako" => "2.8.102", "upstream" => { "version" => "34.0.1" } }
      }
    }
    _tag, names = guard(recipe, "v2.8.103-2")
    check.call(names == ["native"], "serial is ignored for the mapping")
    check.call(flavor_for_tag(recipe, "v2.8.102-2") == "jvm", "jvm line maps to jvm")
    collided = recipe.merge("flavors" => recipe["flavors"].transform_values { |f| f.merge("wrapper_tebako" => "2.8.103") })
    collided_refused = false
    begin
      guard(collided, "v2.8.103-2")
    rescue MappingError => e
      collided_refused = e.message.include?("BOTH flavors")
    end
    check.call(collided_refused, "two same-identity flavors on one line are refused")
    no_match_refused = false
    begin
      guard(recipe, "v2.8.104")
    rescue MappingError => e
      no_match_refused = e.message.include?("matches no flavor")
    end
    check.call(no_match_refused, "a line matching no flavor is refused")

    fallback = {
      "tools" => { "release" => "v2.8.105" },
      "runtime" => {},
      "flavors" => {
        "only" => { "implementation" => "x", "language_version" => "1",
                    "upstream" => { "version" => "1.0" } }
      }
    }
    _tag, fallback_names = guard(fallback, "v2.8.105-2")
    check.call(fallback_names == ["only"], "tools.release supplies the line when no wrapper pin exists")
    missing_line_refused = false
    begin
      recipe_lines({ "runtime" => {},
                     "flavors" => { "only" => { "implementation" => "x" } } })
    rescue RecipeError => e
      missing_line_refused = e.message.include?("carries no valid wrapper line")
    end
    check.call(missing_line_refused, "a recipe with no line is a named refusal")

    old = { "flavors" => { "native" => { "upstream" => { "version" => "34.0.0" } } } }
    new = { "flavors" => { "native" => { "upstream" => { "version" => "34.0.1" } } } }
    check.call(changed_flavors(old, new) == ["native"], "upstream version change is detected")
    tools_only_old = new
    tools_only_new = { "flavors" => { "native" => { "upstream" => { "version" => "34.0.1" },
                                                    "wrapper_tebako" => "2.9.0" } } }
    check.call(changed_flavors(tools_only_old, tools_only_new).empty?, "tooling changes are not a version bump")
    puts "release_tag self-test: #{cases} cases ok"
  end
end
