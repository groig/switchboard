defmodule SwitchboardWeb.LiveWrite do
  @moduledoc false

  # A browser can leave while a request to an upstream is in progress. Let the
  # context finish persisting its outcome even if LiveView cancels its awaiting task.
  def run(fun) do
    Switchboard.TaskSupervisor
    |> Task.Supervisor.async_nolink(fun)
    |> Task.await(:infinity)
  end
end
