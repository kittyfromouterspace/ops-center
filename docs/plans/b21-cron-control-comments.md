# B-21 follow-up: restore section headers in cron_control.ex

ops-agent's review of #120 found that three section comments in
`lib/ops_center/domain/cron_control.ex` had drifted into function bodies:
`# --- set ---` inside the `resume_cron` action, `# --- read ---` inside the
`binding_warning` pipeline, and `# --- helpers ---` above `runs` instead of
above `project`.

Change: move them back to where they stood on c60ac35 (above `set_cron`,
above `list`, between `runs` and `project`). Comments only, no code change;
`mix format` and the full gate stay green.
