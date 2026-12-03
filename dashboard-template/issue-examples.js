/* Illustrative issue records for the board and its design-system examples. */
window.FactoryIssues = (() => {
  "use strict";
  const routing = { id: "routing", name: "Warehouse routing", target: "Nov 27" };
  const service = { id: "service", name: "Service readiness", target: "Dec 04" };
  const workspace = { id: "workspace", name: "Open the inventory workspace", target: "Nov 20" };
  const milestones = [routing, service, workspace];
  const lanes = [
    ["planned", "Planned"], ["working", "In progress"], ["review", "In review"], ["done", "Done"]
  ];

  const replayStart = window.FactoryData.exampleRun(0).started;
  const beforeReplay = minutes => new Date(replayStart - minutes * 60_000).toISOString();
  const routingTitle = "Route pick tickets by warehouse";
  const queueTitle = "Show open fulfillment tickets";

  function issue(id, title, lane, milestone, agentId, priority, evidence = {}) {
    return {
      id, title, lane, milestone, agentId, priority, sample: true, run: null, checkpoint: null, history: [],
      dependencies: [], verification: null, instruction: "", changes: [], workpad: "", ...evidence
    };
  }

  const issues = [
    issue("INV-253", "Add a warehouse fallback", "planned", routing, "planner", "Normal priority", {
      dependencies: [{ id: "INV-248", title: routingTitle, state: "In progress", relation: "Blocked by" }]
    }),
    issue("INV-256", "Show offline printers", "planned", service, "product-manager", "Low priority"),
    issue("INV-248", routingTitle, "working", routing, "auditor", "High priority", {
      checkpoint: {
        summary: "Mixed orders need a ticket for each warehouse.",
        next: "Confirm how the warehouse team should receive an item with no assigned warehouse.",
        detail: "The workpad lists the North and South items from one sample order. The fallback destination is still open."
      },
      history: [
        {
          id: "routing-discovery-02", outcome: "Stopped", started: beforeReplay(120), ended: beforeReplay(98),
          summary: "Product saved the mixed-order example before the operator stopped the run.",
          events: [
            { at: beforeReplay(120), text: "Opened the warehouse-routing workpad." },
            { at: beforeReplay(109), text: "Added an item from North Warehouse, an item from South Warehouse and an unassigned item to the sample order." },
            { at: beforeReplay(98), text: "Operator stopped the run with the routing example saved." }
          ]
        },
        {
          id: "routing-discovery-01", outcome: "Completed", started: beforeReplay(1500), ended: beforeReplay(1486),
          summary: "The Planner recorded how tickets reach the fulfillment queue.",
          events: [
            { at: beforeReplay(1500), text: "Inspected the open fulfillment queue from INV-244." },
            { at: beforeReplay(1486), text: "Saved the ticket fields and the question about missing warehouse assignments." }
          ]
        }
      ],
      dependencies: [{ id: "INV-244", title: queueTitle, state: "Done", relation: "Blocked by" }],
      instruction: "Use the saved mixed order to check each handoff. Keep the item without a warehouse visible to the warehouse team.",
      changes: [{ path: "docs/fulfillment/routing-examples.md", summary: "Added the mixed-order example and its open fallback question." }],
      workpad: "Order 104 contains an item from North Warehouse, an item from South Warehouse and an item without a warehouse. The routing can see open tickets. The destination for the unassigned item still needs a decision."
    }),
    issue("INV-254", "Surface delivery exceptions", "working", service, "react", "Normal priority", {
      checkpoint: {
        summary: "The exception row shows which ticket needs attention.",
        next: "Check that a shift lead can find the failed delivery using only the keyboard.",
        detail: "The sample ticket has a delivery timestamp, printer name and retry count."
      },
      instruction: "Keep the original ticket in the queue while its delivery exception is open.",
      changes: [{ path: "src/fulfillment/DeliveryExceptionRow.tsx", summary: "Show the failed ticket and its printer together." }],
      workpad: "The exception row is implemented. Keyboard navigation still needs verification."
    }),
    issue("INV-247", "Verify ticket group ordering", "review", routing, "qa", "Normal priority", {
      checkpoint: {
        summary: "Older tickets stay first within each group.",
        next: "Review the host result alongside the expected ticket order.",
        detail: "The check opened both warehouse groups, refreshed the queue and compared the resulting sequences."
      },
      verification: {
        outcome: "Passed", at: beforeReplay(210), revision: "5b8a203",
        summary: "Chromium preserved the original ticket order in both warehouse groups after a refresh."
      },
      changes: [{ path: "tests/e2e/ticket-order.spec.ts", summary: "Cover two ticket groups across a refresh." }],
      workpad: "The host run covered equal-priority tickets at the North and South warehouses. QA has supplied the receipt for review."
    }),
    issue("INV-244", queueTitle, "done", routing, "coordinator", "High priority", {
      checkpoint: {
        summary: "Warehouse staff can see outstanding tickets.",
        next: "Use the open queue to verify warehouse routing in INV-248.",
        detail: "The accepted example shows two outstanding tickets and removes a ticket once staff finish it."
      },
      dependencies: [{ id: "INV-248", title: routingTitle, state: "In progress", relation: "Blocks" }],
      workpad: "Product accepted the open-ticket list and the coordinator recorded completion."
    }),
    issue("INV-241", "Record shift handoffs", "done", service, "coordinator", "Normal priority", {
      checkpoint: {
        summary: "Outgoing shift notes appear for the incoming lead.",
        next: "No follow-up work is open.",
        detail: "Acceptance covered saving a handoff note and reading it at the start of the next shift."
      },
      workpad: "The outgoing lead's note is visible on the incoming shift. The coordinator closed the issue."
    }),
    issue("DEMO-180", "Sign in and out securely", "working", workspace, "nextjs-mui", "High priority", {
      url: "https://example.invalid/issues/DEMO-180",
      dependencies: [{
        id: "DEMO-179", title: "Create a demo account", state: "Done", relation: "Blocked by",
        url: "https://example.invalid/issues/DEMO-179"
      }],
      checkpoint: {
        summary: "Apply the Next.js security patch.",
        next: "Verify the dependency change against the sign-in and sign-out browser checks.",
        detail: "The saved browser result covers the earlier checkout. The package files have changed since that run."
      },
      history: [
        {
          id: "auth-patch-02", outcome: "Stopped", started: beforeReplay(180), ended: beforeReplay(164),
          summary: "The dependency change was saved before host verification.",
          events: [
            { at: beforeReplay(180), text: "Reopened the saved sign-in checkpoint." },
            { at: beforeReplay(169), text: "Updated the web package and lockfile." },
            { at: beforeReplay(164), text: "Stopped with browser verification pending." }
          ]
        },
        {
          id: "auth-browser-01", outcome: "Completed", started: beforeReplay(320), ended: beforeReplay(296),
          summary: "The browser checks passed against the earlier dependency version.",
          events: [
            { at: beforeReplay(320), text: "Opened the demo sign-in screen in Chromium." },
            { at: beforeReplay(304), text: "Verified that sign-out removed access to the workspace." },
            { at: beforeReplay(296), text: "Saved the host receipt for this checkout." }
          ]
        }
      ],
      verification: {
        outcome: "Stale", at: beforeReplay(296), revision: "84edc42",
        summary: "Sign-in and sign-out passed on this revision. The later dependency change needs a fresh receipt.",
        output: "Chromium · sign-in-out.spec.ts\nPASS  Sign in to the inventory workspace\nPASS  End the session and revisit a protected page\n2 passed"
      },
      instruction: "Check the locked Next.js version, then rerun tests/e2e/sign-in-out.spec.ts against the updated workspace.",
      changes: [
        { path: "apps/web/package.json", summary: "Updated the Next.js dependency." },
        { path: "package-lock.json", summary: "Recorded the dependency resolution used by the web app." },
        { path: "tests/e2e/sign-in-out.spec.ts", summary: "Check access after a user signs out.",
          patch: " await page.getByRole('button', { name: 'Sign out' }).click();\n+await page.goto('/workspace');\n+await expect(page.getByLabel('Email')).toBeVisible();" }
      ],
      workpad: "The previous host run covered sign-in, sign-out and returning to a protected page. The package update is saved. Record a fresh browser receipt before marking verification complete."
    })
  ];

  return { milestones, lanes, issues };
})();
