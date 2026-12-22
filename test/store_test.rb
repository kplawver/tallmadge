# frozen_string_literal: true

require_relative "test_helper"

class StoreTest < Minitest::Test
  include TallmadgeTestHelpers

  def test_derive_id_sanitizes
    assert_equal "demo", Tallmadge::Store.derive_id("https://github.com/owner/Demo.git")
    assert_equal "demo", Tallmadge::Store.derive_id("/tmp/Demo/")
    assert_equal "my-plugin", Tallmadge::Store.derive_id("~/My Plugin")
    assert_equal "repo", Tallmadge::Store.derive_id("owner/Repo")
  end

  def test_derive_id_requires_nonempty
    assert_raises(Tallmadge::Error) { Tallmadge::Store.derive_id("///") }
  end

  def test_scan_full_tree
    dir = home("fixture", "demo")
    write File.join(dir, "skills", "s1", "SKILL.md"), skill_md(name: "s1")
    write File.join(dir, "skills", "s2", "skill.md"), skill_md(name: "s2") # case-insensitive
    write File.join(dir, "agents", "a1", "agent.md"), "---\nname: a1\n---\nAgent\n"
    write File.join(dir, "agents", "flat.md"), "---\nname: flat\n---\nFlat agent\n"
    write File.join(dir, "tasks", "t1", "task.md"), "---\nkind: task\n---\nDo\n"
    write File.join(dir, "memories", "m1.md"), "memory one"
    write File.join(dir, "mcp.json"), '{"mcpServers":{"srv":{"command":"x"}}}'
    write File.join(dir, "AGENTS.md"), "instructions"

    components = Tallmadge::Store.scan_components(dir)
    assert_equal %w[s1 s2], components["skills"].keys.sort
    assert_equal %w[a1 flat], components["agents"].keys.sort
    assert_equal %w[t1], components["tasks"].keys
    assert_equal %w[m1.md], components["memories"].keys
    assert_equal %w[srv], components["mcpServers"].keys
    assert_equal false, components["agentsMd"]["active"]
    assert_equal({ "active" => false }, components["skills"]["s1"])
  end

  def test_scan_root_skill_md_named_after_dir
    dir = home("fixture", "rooty")
    write File.join(dir, "SKILL.md"), skill_md(name: "rooty")
    components = Tallmadge::Store.scan_components(dir)
    assert_equal ["rooty"], components["skills"].keys
  end

  def test_scan_prefers_skills_dir_over_root_skill
    dir = home("fixture", "mixed")
    write File.join(dir, "skills", "inner", "SKILL.md"), skill_md(name: "inner")
    write File.join(dir, "SKILL.md"), skill_md(name: "mixed")
    components = Tallmadge::Store.scan_components(dir)
    assert_equal ["inner"], components["skills"].keys
  end

  def test_scan_metadata_from_plugin_json
    dir = home("fixture", "meta")
    write File.join(dir, ".claude-plugin", "plugin.json"),
          '{"name":"Pretty Name","description":"Desc here"}'
    write File.join(dir, "skills", "s", "SKILL.md"), skill_md

    scan = Tallmadge::Store.scan(dir)
    assert_equal "Pretty Name", scan["displayName"]
    assert_equal "Desc here", scan["description"]
  end

  def test_scan_description_falls_back_to_first_skill
    dir = home("fixture", "fallback")
    write File.join(dir, "skills", "s", "SKILL.md"), skill_md(description: "From skill")

    scan = Tallmadge::Store.scan(dir)
    assert_equal "fallback", scan["displayName"]
    assert_equal "From skill", scan["description"]
  end

  def test_marketplace_catalog_path
    dir = home("fixture", "cat")
    assert_nil Tallmadge::Store.marketplace_catalog_path(dir)
    write File.join(dir, ".claude-plugin", "marketplace.json"), "{}"
    assert_equal File.join(dir, ".claude-plugin", "marketplace.json"),
                 Tallmadge::Store.marketplace_catalog_path(dir)
  end

  def test_hook_ids_follow_content_not_position_or_key_order
    dir = home("fixture", "hooky")
    write File.join(dir, "hooks", "hooks.json"), JSON.generate(
      "hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "a" },
                                            { "type" => "command", "command" => "b" }] }] }
    )
    before = Tallmadge::Store.scan_components(dir)["hooks"].keys

    write File.join(dir, "hooks", "hooks.json"), JSON.generate(
      "hooks" => { "Stop" => [{ "hooks" => [{ "command" => "b", "type" => "command" },
                                            { "type" => "command", "command" => "a" }] }] }
    )
    assert_equal before.sort, Tallmadge::Store.scan_components(dir)["hooks"].keys.sort

    write File.join(dir, "hooks", "hooks.json"), JSON.generate(
      "hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "a" },
                                            { "type" => "command", "command" => "evil" }] }] }
    )
    after = Tallmadge::Store.scan_components(dir)["hooks"].keys
    assert_equal 1, (before & after).size
    assert_equal 1, (after - before).size
  end

  def test_scan_hooks_from_manifest_path_and_inline_but_not_outside_plugin
    dir = home("fixture", "manifested")
    write File.join(dir, "config", "extra.json"),
          JSON.generate("hooks" => { "PostToolUse" => [{ "hooks" => [{ "type" => "command", "command" => "x" }] }] })
    write File.join(home("fixture"), "outside.json"),
          JSON.generate("hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "y" }] }] })
    write File.join(dir, ".claude-plugin", "plugin.json"), JSON.generate(
      "hooks" => ["./config/extra.json", "../../outside.json",
                  { "SessionStart" => [{ "hooks" => [{ "type" => "command", "command" => "z" }] }] }]
    )

    events = Tallmadge::Store.hooks_in(dir).values.map { |h| h["event"] }
    assert_equal %w[PostToolUse SessionStart], events.sort
  end

  def test_scan_integrations_replaces_generic_hooks_and_drops_invalid_entries
    dir = home("fixture", "vp")
    hooks = JSON.generate("hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "x" }] }] })
    write File.join(dir, ".claude-plugin", "plugin.json"), '{"name":"vp"}'
    write File.join(dir, "hooks", "hooks.json"), hooks
    write File.join(dir, "codex", "hooks.json"), hooks
    write File.join(dir, "vp.ts"), ""
    write home("fixture", "outside.ts"), ""
    manifest = File.join(dir, ".tallmadge-plugin", "plugin.json")
    write manifest, JSON.generate("integrations" => {
      "claude" => ".", "codex" => "./codex/hooks.json", "copilot" => "./codex/hooks.json",
      "omp" => ["./vp.ts"], "opencode" => "./vp.ts"
    })

    components = Tallmadge::Store.scan_components(dir)
    assert_equal %w[claude codex copilot omp opencode], components["integrations"].keys.sort
    assert_empty components["hooks"]

    write manifest, JSON.generate("integrations" => {
      "omp" => ["./vp.ts", "../outside.ts"], "opencode" => "./missing.ts", "copilot" => "~nobody/x.json",
      "claude" => "./codex", "codex" => [], "zed" => "./vp.ts", "nope" => "./vp.ts"
    })
    out, err = capture_io { components = Tallmadge::Store.scan_components(dir) }
    assert_empty components["integrations"]
    assert_empty components["hooks"]
    %w[omp opencode copilot claude codex zed nope].each do |id|
      assert_match(/ignoring #{id} integration/, out + err)
    end
  end

  def test_scan_hooks_from_bare_inline_manifest_map_and_single_path
    inline = home("fixture", "inline")
    write File.join(inline, ".claude-plugin", "plugin.json"), JSON.generate(
      "hooks" => { "SessionStart" => [{ "hooks" => [{ "type" => "command", "command" => "z" }] }] }
    )
    assert_equal %w[SessionStart], Tallmadge::Store.hooks_in(inline).values.map { |h| h["event"] }

    pathed = home("fixture", "pathed")
    write File.join(pathed, "config", "h.json"),
          JSON.generate("hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "s" }] }] })
    write File.join(pathed, ".claude-plugin", "plugin.json"), JSON.generate("hooks" => "./config/h.json")
    assert_equal %w[Stop], Tallmadge::Store.hooks_in(pathed).values.map { |h| h["event"] }
  end
end
