defmodule AtlasTui.Model.StatusLine do
  @moduledoc """
  What the status line says of Control beyond the page itself: why there is no Control
  content while not connected, the contract Control speaks, and the last hint.
  """

  # `offline`: why there is no Control content while not connected, as the client knows
  # it (the status line says it in plain words): nil (connecting, or connected),
  # `:no_tunnel`, `:unreachable`, `:silent`, `:refused`.
  # `control_spec`: the contract Control speaks, as its welcome said (nil before one, or
  # none); the status line warns when it is not this build's (D-0105).
  # `last_hint`: the update of the last page a hint sent, or nil.
  defstruct offline: nil, control_spec: nil, last_hint: nil
end
