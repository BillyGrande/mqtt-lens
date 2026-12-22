defmodule MqttLens.DepsAdvisoryTest do
  @moduledoc """
  Guard against a return of known dependency advisories.

  phoenix_live_view, first fixed version of all: 1.2.17.

    * EEF-CVE-2026-134907 / GHSA-f5hf-p5g8-367m (ml-73p, high).
      Affected in 1.2.x: 1.2.0-rc.0 to 1.2.16.
    * EEF-CVE-2026-147458 / GHSA-2q9v-377w-w77r (ml-73p, medium).
      Affected in 1.2.x: 1.2.14 to 1.2.16.
    * EEF-CVE-2026-144882 / GHSA-f9gv-6744-g3xg (ml-73p, low).
      Affected in 1.2.x: 1.2.0-rc.0 to 1.2.16.
    * EEF-CVE-2026-144442 / GHSA-j3px-pm98-mpw3 (ml-xlz).
      XSS in `Phoenix.Component.dynamic_tag/1`. Affected: 1.2.0-rc.0 to 1.2.15.

  plug, first fixed version of all: 1.21.0.

    * EEF-CVE-2026-135639 / GHSA-6r8m-cqfq-8qpg (ml-73p, high).
      Affected: 1.4.0-rc.0 to 1.20.4.
    * EEF-CVE-2026-130409 / GHSA-5jv6-8w5h-28gw (ml-73p, high).
      Affected: 1.15.0 to 1.20.4.
    * EEF-CVE-2026-155471 / GHSA-98gh-x2cw-f3v8 (ml-73p, low).
      Affected: 0.1.0 to the last 1.20.x. No 1.20.x release has the fix.

  phoenix (ml-hp6): EEF-CVE-2026-121807 / GHSA-mp48-9ff3-7rrv.
  The socket decodes large messages without a heap limit. Affected:
  1.8.0-rc.0 to 1.8.17. First fixed version: 1.8.18.
  """
  use ExUnit.Case, async: true

  @live_view_first_fixed "1.2.17"
  @plug_first_fixed "1.21.0"
  @phoenix_first_fixed "1.8.18"

  test "loaded phoenix_live_view is at or above the first fixed version" do
    vsn = Application.spec(:phoenix_live_view, :vsn)
    assert vsn, "phoenix_live_view is not loaded"

    loaded = to_string(vsn)

    assert Version.compare(loaded, @live_view_first_fixed) in [:gt, :eq],
           "phoenix_live_view #{loaded} is affected by EEF-CVE-2026-134907, " <>
             "EEF-CVE-2026-147458 and EEF-CVE-2026-144882; " <>
             "upgrade to #{@live_view_first_fixed} or later"
  end

  test "loaded plug is at or above the first fixed version" do
    vsn = Application.spec(:plug, :vsn)
    assert vsn, "plug is not loaded"

    loaded = to_string(vsn)

    assert Version.compare(loaded, @plug_first_fixed) in [:gt, :eq],
           "plug #{loaded} is affected by one or more of EEF-CVE-2026-135639, " <>
             "EEF-CVE-2026-130409 and EEF-CVE-2026-155471; " <>
             "upgrade to #{@plug_first_fixed} or later"
  end

  test "loaded phoenix is at or above the first fixed version" do
    vsn = Application.spec(:phoenix, :vsn)
    assert vsn, "phoenix is not loaded"

    loaded = to_string(vsn)

    assert Version.compare(loaded, @phoenix_first_fixed) in [:gt, :eq],
           "phoenix #{loaded} is affected by EEF-CVE-2026-121807; " <>
             "upgrade to #{@phoenix_first_fixed} or later"
  end
end
