/* Generated from workflows/WORKFLOW.md by scripts/generate_dashboard_workflow.py. */
window.FactoryWorkflow = {
  "agents": {
    "planner": {
      "name": "Planner",
      "group": "Planning",
      "color": "blue",
      "definition": "Turns an issue into a bounded plan with acceptance criteria, dependencies and local checks.",
      "output": "Delivery plan"
    },
    "product-manager": {
      "name": "Product manager",
      "group": "Product",
      "color": "peach",
      "definition": "Resolves product choices with Design and Staff, then checks the delivered behavior against the acceptance criteria.",
      "output": "Product decisions and acceptance"
    },
    "product-designer": {
      "name": "Product designer",
      "group": "Product",
      "color": "rose",
      "definition": "Specifies the experience before tasking and verifies the rendered product on the required viewports.",
      "output": "Design specification and conformance review"
    },
    "tasker": {
      "name": "Tasker",
      "group": "Planning",
      "color": "sand",
      "definition": "Breaks the approved plan and design into ordered, testable tasks with a clear owner for each change.",
      "output": "Implementation tasks"
    },
    "auditor": {
      "name": "Auditor",
      "group": "Assurance",
      "color": "violet",
      "definition": "Checks the plan, design and tasks for gaps before implementation can begin.",
      "output": "Readiness audit"
    },
    "dotnet": {
      "name": ".NET engineer",
      "group": "Engineering",
      "color": "teal",
      "definition": "Implements the assigned backend changes and verifies behavior through the service entry points.",
      "output": "Backend implementation and tests"
    },
    "react": {
      "name": "React engineer",
      "group": "Engineering",
      "color": "blue",
      "definition": "Implements assigned React components and interactions from the approved design and task list.",
      "output": "Frontend implementation and tests"
    },
    "nextjs-mui": {
      "name": "Next.js engineer",
      "group": "Engineering",
      "color": "slate",
      "definition": "Builds the assigned Next.js and MUI views using the project’s components and design tokens.",
      "output": "Next.js implementation and tests"
    },
    "qa": {
      "name": "QA engineer",
      "group": "Assurance",
      "color": "rose",
      "definition": "Exercises the running product and maps each acceptance criterion to observed behavior and test results.",
      "output": "Verification results"
    },
    "staff-engineer": {
      "name": "Staff engineer",
      "group": "Engineering",
      "color": "slate",
      "definition": "Advises on technical feasibility and leads engineering review of the exact implementation.",
      "output": "Technical decisions and review"
    },
    "code-reviewer": {
      "name": "Code reviewer",
      "group": "Assurance",
      "color": "sand",
      "definition": "Independently reviews the implementation for correctness, isolation and test coverage.",
      "output": "Independent code review"
    },
    "coordinator": {
      "name": "Coordinator",
      "group": "Delivery",
      "color": "teal",
      "definition": "Brings the final checks together, reconciles findings and verifies the merge before closing the issue.",
      "output": "Verified merge and issue outcome"
    }
  },
  "stages": [
    {
      "id": "plan",
      "name": "Planning",
      "team": [
        "planner"
      ]
    },
    {
      "id": "clarify",
      "name": "Clarification",
      "team": [
        "product-manager",
        "product-designer",
        "staff-engineer"
      ]
    },
    {
      "id": "task",
      "name": "Task breakdown",
      "team": [
        "tasker"
      ]
    },
    {
      "id": "audit",
      "name": "Readiness audit",
      "team": [
        "auditor"
      ]
    },
    {
      "id": "implement",
      "name": "Implementation",
      "team": [
        "dotnet",
        "nextjs-mui",
        "react",
        "staff-engineer"
      ]
    },
    {
      "id": "qa",
      "name": "Verification",
      "team": [
        "qa"
      ]
    },
    {
      "id": "review",
      "name": "Engineering review",
      "team": [
        "staff-engineer",
        "code-reviewer"
      ]
    },
    {
      "id": "evaluate",
      "name": "Acceptance",
      "team": [
        "product-manager",
        "product-designer"
      ]
    },
    {
      "id": "merge",
      "name": "Recheck and merge",
      "team": [
        "coordinator"
      ]
    }
  ]
};
