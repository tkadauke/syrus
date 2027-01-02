---
title: Agent provider probes
description: Check an agent provider end to end without creating a Job.
---

The admin provider-probe API checks that a configured agent provider can start
on a selected worker operating system and make an exact MCP tool call. Starting
a probe returns an id immediately; polling that id returns a typed result.

Provider probes do not create Jobs or workflow records. Results distinguish a
start failure, a missing or incorrect tool call, a timeout, and a provider
error, so monitoring can alert on stable codes instead of interpreting error
messages.

In Actions, administrators can choose **Admin · Probe provider**, select a
provider and worker operating system, and submit the form. Syrus returns the
queued probe ID. Queueing a probe does not establish that the provider passed.
