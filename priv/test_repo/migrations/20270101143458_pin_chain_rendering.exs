# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Test.Repo.Migrations.PinChainRendering do
  @moduledoc """
  The ledger chain functions, with their rendering settings pinned (see
  "Rendering" in `AshDiscreteBusinessEvents.Ledger.ChainSQL`), and their
  triggers, which dropping the old functions takes with them.
  """

  use Ecto.Migration

  def up do
    execute("""
    DROP TRIGGER IF EXISTS bizev_ledger_events_chain ON ledger_events;
    """)

    execute("""
    DROP FUNCTION IF EXISTS bizev_ledger_events_chain_fn() CASCADE;
    """)

    execute("""
    DROP TRIGGER IF EXISTS bizev_ledger_simulation_events_chain ON ledger_simulation_events;
    """)

    execute("""
    DROP FUNCTION IF EXISTS bizev_ledger_simulation_events_chain_fn() CASCADE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION bizev_ledger_events_chain_fn() RETURNS trigger AS $fn$
    DECLARE
      prev text;
    BEGIN
      SELECT hash INTO prev
      FROM ledger_events
      WHERE region = NEW.region
      ORDER BY sequence DESC
      LIMIT 1;

      NEW.previous_hash := prev;
      NEW.hash := encode(sha256(convert_to(concat_ws('|',
           coalesce(NEW.previous_hash, ''),
           coalesce(NEW.record_id::text, ''),
           coalesce(NEW.version::text, ''),
           coalesce(NEW.occurred_at::text, ''),
           coalesce(NEW.observed_at::text, ''),
           coalesce(NEW.resource::text, ''),
           coalesce(NEW.action::text, ''),
           coalesce(NEW.action_type::text, ''),
           coalesce(NEW.subject_type::text, ''),
           coalesce(NEW.subject_external_id::text, ''),
           coalesce(NEW.subject_stream::text, ''),
           coalesce(NEW.actor_type::text, ''),
           coalesce(NEW.actor_external_id::text, ''),
           coalesce(NEW.actor_display::text, ''),
           coalesce(NEW.data::text, ''),
           coalesce(NEW.context::text, ''),
           coalesce(NEW.provenance::text, ''),
           coalesce(NEW.supersedes_event_id::text, ''),
           coalesce(NEW.delivery_key::text, ''),
           coalesce(NEW.region::text, ''),
           coalesce(NEW.residency_tag::text, '')), 'UTF8')), 'hex');

      RETURN NEW;
    END;
    $fn$ LANGUAGE plpgsql
    SET TimeZone TO 'UTC'
    SET DateStyle TO 'ISO, MDY'
    SET IntervalStyle TO 'postgres'
    SET extra_float_digits TO '1';
    """)

    execute("""
    -- bizev_ledger_events_chain_fn: cb8fbddca05e1f99
    CREATE TRIGGER bizev_ledger_events_chain
      BEFORE INSERT ON ledger_events
      FOR EACH ROW EXECUTE FUNCTION bizev_ledger_events_chain_fn();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION bizev_ledger_simulation_events_chain_fn() RETURNS trigger AS $fn$
    DECLARE
      prev text;
    BEGIN
      SELECT hash INTO prev
      FROM ledger_simulation_events
      WHERE region = NEW.region
      ORDER BY sequence DESC
      LIMIT 1;

      NEW.previous_hash := prev;
      NEW.hash := encode(sha256(convert_to(concat_ws('|',
           coalesce(NEW.previous_hash, ''),
           coalesce(NEW.record_id::text, ''),
           coalesce(NEW.version::text, ''),
           coalesce(NEW.occurred_at::text, ''),
           coalesce(NEW.observed_at::text, ''),
           coalesce(NEW.resource::text, ''),
           coalesce(NEW.action::text, ''),
           coalesce(NEW.action_type::text, ''),
           coalesce(NEW.subject_type::text, ''),
           coalesce(NEW.subject_external_id::text, ''),
           coalesce(NEW.subject_stream::text, ''),
           coalesce(NEW.actor_type::text, ''),
           coalesce(NEW.actor_external_id::text, ''),
           coalesce(NEW.actor_display::text, ''),
           coalesce(NEW.data::text, ''),
           coalesce(NEW.context::text, ''),
           coalesce(NEW.provenance::text, ''),
           coalesce(NEW.supersedes_event_id::text, ''),
           coalesce(NEW.delivery_key::text, ''),
           coalesce(NEW.region::text, ''),
           coalesce(NEW.residency_tag::text, '')), 'UTF8')), 'hex');

      RETURN NEW;
    END;
    $fn$ LANGUAGE plpgsql
    SET TimeZone TO 'UTC'
    SET DateStyle TO 'ISO, MDY'
    SET IntervalStyle TO 'postgres'
    SET extra_float_digits TO '1';
    """)

    execute("""
    -- bizev_ledger_simulation_events_chain_fn: 8cb285b471309eeb
    CREATE TRIGGER bizev_ledger_simulation_events_chain
      BEFORE INSERT ON ledger_simulation_events
      FOR EACH ROW EXECUTE FUNCTION bizev_ledger_simulation_events_chain_fn();
    """)
  end

  def down do
    execute("""
    DROP TRIGGER IF EXISTS bizev_ledger_simulation_events_chain ON ledger_simulation_events;
    """)

    execute("""
    DROP FUNCTION IF EXISTS bizev_ledger_simulation_events_chain_fn() CASCADE;
    """)

    execute("""
    DROP TRIGGER IF EXISTS bizev_ledger_events_chain ON ledger_events;
    """)

    execute("""
    DROP FUNCTION IF EXISTS bizev_ledger_events_chain_fn() CASCADE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION bizev_ledger_simulation_events_chain_fn() RETURNS trigger AS $fn$
    DECLARE
      prev text;
    BEGIN
      SELECT hash INTO prev
      FROM ledger_simulation_events
      WHERE region = NEW.region
      ORDER BY sequence DESC
      LIMIT 1;

      NEW.previous_hash := prev;
      NEW.hash := encode(sha256(convert_to(concat_ws('|',
           coalesce(NEW.previous_hash, ''),
           coalesce(NEW.record_id::text, ''),
           coalesce(NEW.version::text, ''),
           coalesce(NEW.occurred_at::text, ''),
           coalesce(NEW.observed_at::text, ''),
           coalesce(NEW.resource::text, ''),
           coalesce(NEW.action::text, ''),
           coalesce(NEW.action_type::text, ''),
           coalesce(NEW.subject_type::text, ''),
           coalesce(NEW.subject_external_id::text, ''),
           coalesce(NEW.subject_stream::text, ''),
           coalesce(NEW.actor_type::text, ''),
           coalesce(NEW.actor_external_id::text, ''),
           coalesce(NEW.actor_display::text, ''),
           coalesce(NEW.data::text, ''),
           coalesce(NEW.context::text, ''),
           coalesce(NEW.provenance::text, ''),
           coalesce(NEW.supersedes_event_id::text, ''),
           coalesce(NEW.delivery_key::text, ''),
           coalesce(NEW.region::text, ''),
           coalesce(NEW.residency_tag::text, '')), 'UTF8')), 'hex');

      RETURN NEW;
    END;
    $fn$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER bizev_ledger_simulation_events_chain
      BEFORE INSERT ON ledger_simulation_events
      FOR EACH ROW EXECUTE FUNCTION bizev_ledger_simulation_events_chain_fn();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION bizev_ledger_events_chain_fn() RETURNS trigger AS $fn$
    DECLARE
      prev text;
    BEGIN
      SELECT hash INTO prev
      FROM ledger_events
      WHERE region = NEW.region
      ORDER BY sequence DESC
      LIMIT 1;

      NEW.previous_hash := prev;
      NEW.hash := encode(sha256(convert_to(concat_ws('|',
           coalesce(NEW.previous_hash, ''),
           coalesce(NEW.record_id::text, ''),
           coalesce(NEW.version::text, ''),
           coalesce(NEW.occurred_at::text, ''),
           coalesce(NEW.observed_at::text, ''),
           coalesce(NEW.resource::text, ''),
           coalesce(NEW.action::text, ''),
           coalesce(NEW.action_type::text, ''),
           coalesce(NEW.subject_type::text, ''),
           coalesce(NEW.subject_external_id::text, ''),
           coalesce(NEW.subject_stream::text, ''),
           coalesce(NEW.actor_type::text, ''),
           coalesce(NEW.actor_external_id::text, ''),
           coalesce(NEW.actor_display::text, ''),
           coalesce(NEW.data::text, ''),
           coalesce(NEW.context::text, ''),
           coalesce(NEW.provenance::text, ''),
           coalesce(NEW.supersedes_event_id::text, ''),
           coalesce(NEW.delivery_key::text, ''),
           coalesce(NEW.region::text, ''),
           coalesce(NEW.residency_tag::text, '')), 'UTF8')), 'hex');

      RETURN NEW;
    END;
    $fn$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER bizev_ledger_events_chain
      BEFORE INSERT ON ledger_events
      FOR EACH ROW EXECUTE FUNCTION bizev_ledger_events_chain_fn();
    """)
  end
end
