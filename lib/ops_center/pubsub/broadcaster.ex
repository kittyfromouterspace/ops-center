defmodule OpsCenter.PubSub.Broadcaster do
  @moduledoc """
  Centralized PubSub broadcasting for real-time infrastructure updates.

  ## Topics

  - `ops_center:metrics` - Server/VM metrics from the fusebox heartbeat (B-170)
  - `ops_center:vms` - VM lifecycle events from FirecrackerManager
  - `ops_center:deployments` - Deployment progress from AnsibleRunner
  - `ops_center:health` - Health check results
  - `ops_center:fusebox_vm_events` - Real-time VM events from Fusebox nodes

  ## Usage

      # Subscribe to a topic
      OpsCenter.PubSub.Broadcaster.subscribe(:metrics)

      # Broadcast an event
      OpsCenter.PubSub.Broadcaster.broadcast(:metrics, %{server_id: id, cpu: 45, memory: 60})

      # Subscribe to a specific resource
      OpsCenter.PubSub.Broadcaster.subscribe(:metrics, server_id)
  """

  @pubsub OpsCenter.PubSub

  @topics %{
    metrics: "ops_center:metrics",
    vms: "ops_center:vms",
    deployments: "ops_center:deployments",
    health: "ops_center:health",
    backups: "ops_center:backups",
    provisioning: "ops_center:provisioning",
    alerts: "ops_center:alerts",
    agent: "ops_center:agent",
    fusebox_vm_events: "ops_center:fusebox_vm_events",
    replicas: "ops_center:replicas",
    intents: "ops_center:intents",
    campaigns: "ops_center:campaigns",
    peer_health: "ops_center:peer_health",
    security: "ops_center:security",
    build_queue: "ops_center:build_queue",
    # B-3024: approval card churn (created / approved / rejected) and
    # auto-created incident drafts. Consumed by ApiSocket.SurfaceNotifier.
    approvals: "ops_center:approvals",
    incidents: "ops_center:incidents",
    # B-3240: a traffic bucket was (re)written — Mission Control's graph and
    # the per-project traffic tab re-read their rollups.
    traffic: "ops_center:traffic"
  }

  @doc "Subscribe to a topic for all events."
  def subscribe(topic) when is_atom(topic) do
    Phoenix.PubSub.subscribe(@pubsub, topic_name(topic))
  end

  @doc "Subscribe to a topic scoped to a specific resource ID."
  def subscribe(topic, resource_id) when is_atom(topic) do
    Phoenix.PubSub.subscribe(@pubsub, topic_name(topic, resource_id))
  end

  @doc "Unsubscribe from a topic."
  def unsubscribe(topic) when is_atom(topic) do
    Phoenix.PubSub.unsubscribe(@pubsub, topic_name(topic))
  end

  @doc "Unsubscribe from a scoped topic."
  def unsubscribe(topic, resource_id) when is_atom(topic) do
    Phoenix.PubSub.unsubscribe(@pubsub, topic_name(topic, resource_id))
  end

  @doc "Broadcast an event to all subscribers of a topic."
  def broadcast(topic, payload) when is_atom(topic) do
    Phoenix.PubSub.broadcast(@pubsub, topic_name(topic), {topic, payload})
  end

  @doc "Broadcast an event to both the general topic and a resource-scoped topic."
  def broadcast(topic, resource_id, payload) when is_atom(topic) do
    Phoenix.PubSub.broadcast(@pubsub, topic_name(topic), {topic, payload})
    Phoenix.PubSub.broadcast(@pubsub, topic_name(topic, resource_id), {topic, payload})
  end

  defp topic_name(topic) do
    Map.fetch!(@topics, topic)
  end

  defp topic_name(topic, resource_id) do
    "#{topic_name(topic)}:#{resource_id}"
  end
end
