# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.JobTimeout do
  @moduledoc """
  A source-side job was still running when the adapter's poll limit ran
  out (Bulk 2.0: a query job that never reached `JobComplete`). The batch
  is not downloaded — an unfinished job is never read as done — and the
  sync FAILs visibly; the feed pauses, it does not degrade.

  The adapter answers `{:error, :job_timeout}`; `Adapters.Sync` returns
  `{:error, %JobTimeout{}}` carrying what the completed portion of the
  run achieved, exactly as `Adapters.BudgetExhausted` does: `landed`,
  `batches`, `refused`, and the `cursor` to park on (the last completed
  batch's, or the one the run started from). The next sync resumes from
  it.
  """

  use Splode.Error,
    fields: [:message, :landed, :cursor, batches: 0, refused: [], reason: :job_timeout],
    class: :invalid

  @impl true
  def message(%{message: message}) when is_binary(message), do: message

  def message(_error) do
    "the source's query job did not complete within the adapter's poll limit — " <>
      "the feed pauses; the next sync resumes from the cursor"
  end
end
