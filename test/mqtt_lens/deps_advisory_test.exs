defmodule MqttLens.DepsAdvisoryTest do
  @moduledoc """
  Guard against a return of two dependency advisories.

  phoenix_live_view (ml-xlz): EEF-CVE-2026-144442 / GHSA-j3px-pm98-mpw3.
  XSS in `Phoenix.Component.dynamic_tag/1`. Affected: 1.2.0-rc.0 to 1.2.15.
  First fixed version: 1.2.16.

  phoenix (ml-hp6): EEF-CVE-2026-121807 / GHSA-mp48-9ff3-7rrv.
  The socket decodes large messages without a heap limit. Affected:
  1.8.0-rc.0 to 1.8.17. First fixed version: 1.8.18.
  """
  use ExUnit.Case, async: true

  @first_fixed "1.2.16"
  @phoenix_first_fixed "1.8.18"

  test "loaded phoenix_live_view is at or above the first fixed version" do
    vsn = Application.spec(:phoenix_live_view, :vsn)
    assert vsn, "phoenix_live_view is not loaded"

    loaded = to_string(vsn)

    assert Version.compare(loaded, @first_fixed) in [:gt, :eq],
           "phoenix_live_view #{loaded} is affected by EEF-CVE-2026-144442; " <>
             "upgrade to #{@first_fixed} or later"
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
