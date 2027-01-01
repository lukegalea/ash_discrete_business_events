# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Vocabulary do
  @moduledoc """
  The names stored rows are made of (regions, sources, streams, event
  kinds), made available before a read needs them.

  Those columns are atoms stored as text, and a stored value becomes an
  atom again only if that atom already exists: stored data never creates
  one. Outside a release the VM loads modules on demand, so the atoms of
  a source or a mapping exist only once the module declaring it is
  loaded. A VM that reads before it writes (a console, a report) would
  refuse its own rows.

  `load/1` loads the modules of the resource's application and of this
  package, where the names are declared. The resource macros run it as a
  preparation on every read action, a host's own included. It does the
  work once per application and VM.

  A value no loaded module names (an event kind since deleted from the
  code) still fails the read: keep naming retired kinds somewhere in the
  application while their rows exist.
  """

  use Ash.Resource.Preparation

  @package :ash_discrete_business_events

  @impl true
  def prepare(query, _opts, _context) do
    load(query.resource)
    query
  end

  # Loads code; reads no clock and no data.
  @impl true
  def temporal_safe?(_opts), do: true

  @doc "Loads every module that can name a value stored in `resource`'s rows."
  @spec load(module()) :: :ok
  def load(resource) when is_atom(resource) do
    Enum.each([@package, Application.get_application(resource)], &load_application/1)
  end

  defp load_application(nil), do: :ok

  defp load_application(app) do
    key = {__MODULE__, app}

    with false <- :persistent_term.get(key, false),
         modules when is_list(modules) <- Application.spec(app, :modules) do
      # A module that cannot load (an optional dependency is absent) is no
      # reason to fail a read, so the result is not checked.
      _ = Code.ensure_all_loaded(modules)
      :persistent_term.put(key, true)
    end

    :ok
  end
end
