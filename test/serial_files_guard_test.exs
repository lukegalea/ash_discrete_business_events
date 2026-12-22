# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ast-forks/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SerialFilesGuardTest do
  # The checks are ScopedEnv.Guard.Case's (plain file reads, no database). Every list only
  # shrinks: make a file async, or move its write to ScopedEnv.Test, then delete its line.
  use ScopedEnv.Guard.Case,
    # Serial test files when the guard went in.
    serial_seed: ~w(
      test/corrections_test.exs
      test/digest_test.exs
      test/lineage_leak_test.exs
      test/lineage_test.exs
      test/mapping_backfill_test.exs
      test/mapping_compiler_test.exs
      test/projection_test.exs
      test/retention_test.exs
      test/salesforce_bulk20_corpus_csv_test.exs
      test/salesforce_bulk20_test.exs
      test/simulation_host_base_test.exs
      test/simulation_isolation_test.exs
      test/simulation_projection_test.exs
    )
end
