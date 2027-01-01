# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

# Run by test/cold_vm_read_test.exs in a VM of its own, never by this suite's.
# It inserts a row with SQL (rolled back with the sandbox connection) and reads
# it through the resource. Whatever it must not name as an atom comes in as a
# string.

settings = System.fetch_env!("COLD_VM_SETTINGS") |> Base.decode64!() |> :erlang.binary_to_term()
Application.put_all_env(settings.env)

{:ok, _} = Application.ensure_all_started(:ash_postgres)
:ok = Application.load(:ash_discrete_business_events)
{:ok, _} = settings.repo.start_link()
:ok = Ecto.Adapters.SQL.Sandbox.checkout(settings.repo)

exists? = fn name ->
  try do
    is_atom(String.to_existing_atom(name))
  rescue
    ArgumentError -> false
  end
end

settings.repo.query!(settings.insert)

resource = Module.concat([settings.resource])
Code.ensure_loaded!(resource)
cold = Enum.reject(settings.names, exists?)

[row] =
  case settings.read do
    :ash ->
      Ash.read!(resource, authorize?: false)

    :landed_versions ->
      AshDiscreteBusinessEvents.Adapters.Sync.landed_versions(resource, "cold-run")
  end

values = Enum.map(settings.fields, &to_string(Map.fetch!(row, String.to_existing_atom(&1))))
IO.puts("COLD " <> Enum.join(cold, ","))
IO.puts("READ " <> Enum.join(values, ","))
