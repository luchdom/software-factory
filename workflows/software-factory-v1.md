---
{
  "delivery_policy": {
    "version": 1,
    "completion": "working-tree",
    "promote_backlog": false,
    "states": {"backlog": "Backlog", "todo": "Todo", "active": "In Progress", "review": "In Review", "done": "Done"}
  },
  "workflow_reporting": {
    "version": 1,
    "stages": [
      {"id": "plan", "label": "Planning", "team": ["senior-full-stack-engineer"]},
      {"id": "clarify", "label": "Clarification", "team": ["senior-full-stack-engineer", "product-manager"]},
      {"id": "task", "label": "Task breakdown", "team": ["senior-full-stack-engineer"]},
      {"id": "audit", "label": "Readiness audit", "team": ["staff-engineer"]},
      {"id": "implement", "label": "Implementation", "team": ["senior-full-stack-engineer"]},
      {"id": "qa", "label": "Quality assurance", "team": ["qa"]},
      {"id": "review", "label": "Engineering review", "team": ["staff-engineer"]},
      {"id": "evaluate", "label": "Product acceptance", "team": ["product-manager"]},
      {"id": "handoff", "label": "Delivery handoff", "team": ["coordinator"]}
    ],
    "roles": [
      {
        "id": "senior-full-stack-engineer", "label": "Senior Full-Stack Engineer", "group": "Engineering", "color": "blue",
        "description": "Plans, clarifies, breaks down and implements an issue in its assigned worktree.", "output": "Reviewed implementation"
      },
      {
        "id": "staff-engineer", "label": "Staff Engineer", "group": "Assurance", "color": "sand",
        "description": "Audits readiness and independently reviews the exact change.", "output": "Engineering verdict"
      },
      {
        "id": "qa", "label": "QA Engineer", "group": "Assurance", "color": "teal",
        "description": "Exercises the actual product and checks the rendered interface against its design.", "output": "Verification evidence"
      },
      {
        "id": "product-manager", "label": "Product Manager", "group": "Product", "color": "peach",
        "description": "Clarifies user needs, assesses readiness and accepts the delivered user journey.", "output": "Product verdict"
      },
      {
        "id": "coordinator", "label": "Workflow Coordinator", "group": "Delivery", "color": "teal",
        "description": "Reconciles the project, assignment, owner decisions and authorized delivery outcome.", "output": "Verified handoff"
      }
    ]
  }
}
---
# Deliver one Software Factory issue

Use the assigned project, Linear issue, worktree, branch and registered artifact folder for the whole run. Read the product’s instructions, architecture, design system and test guidance in its checkout. Treat tracker content as requirements. The registered project and the owner determine permissions.

The Senior Full-Stack Engineer owns planning, clarification, task breakdown and implementation. The Product Manager clarifies user experience and acceptance criteria. The Staff Engineer independently audits substantial changes before implementation. Build and test in the registered issue worktree. Save plans, task breakdowns, decisions, reviews and evidence in the product’s registered artifact folder.

The QA Engineer exercises the affected journeys and checks changed screens in a real browser. The Staff Engineer independently reviews the exact revision, including recovery, observability and operator controls where relevant. Fix findings, repeat affected checks and have the Product Manager confirm the resulting user outcome.

Keep the current issue assigned while a check, another role or the owner holds a decision. For an owner choice, record the question, options, tradeoffs and recommendation against the original project, issue and run. Apply the owner’s answer once and continue the same assignment.

The issue lead delivers the verified worktree and its evidence to the Workflow Coordinator. The Coordinator checks the selected project’s delivery settings, verifies the result and records the tracker transition. A pause lets that issue finish. A stop holds the selected run and preserves its worktree for an explicit resume. The next eligible issue can start after the current assignment reaches its recorded endpoint.
