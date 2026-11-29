// Сторінка запуску менеджера рендером (відгук викладача до WS6, пункт 2): AC-TASK-12, 15 і 18 перевіряємо там, де їх
// побачить PM, — у розмітці RunDetail, а не лише в допоміжних функціях (groupBySection, requiredLabel, canCompleteTask;
// їхні тести — tests/runs/run-page.test.tsx). Якщо умову canCompleteTask прибрати зі сторінки, тест AC-TASK-18 впаде.
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { RunDetail } from "@/app/(app)/runs/[id]/_components/run-detail";

const B = "a0000000-0000-0000-0000-000000000003";
const C = "a0000000-0000-0000-0000-000000000004";

const task = (id: string, name: string, section: string, position: number, required: boolean, assignee: string) => ({
  id,
  section_name: section,
  section_position: section === "Before move-in" ? 1 : 2,
  position,
  name,
  required,
  assignee_id: assignee,
  status: "to_do",
});

// Запуск «Tenant move-in», як в AC-TASK-12: «Before move-in» — 2 задачі, «Move-in day» — 3; обов'язкових 3, ні — 2.
// Задачі навмисно не по порядку: групування й порядок — справа сторінки.
const tasks = [
  task("t4", "Hand over the keys", "Move-in day", 1, true, B),
  task("t2", "Inspect the apartment", "Before move-in", 2, true, C),
  task("t6", "Record meter readings", "Move-in day", 3, false, B),
  task("t1", "Sign the lease agreement", "Before move-in", 1, true, B),
  task("t5", "Order cleaning", "Move-in day", 2, false, B),
];

const render = (viewer: { id: string; role: "manager" | "admin"; email: string }) =>
  renderToStaticMarkup(
    <RunDetail
      run={{ id: "r1", case_name: "Apartment 3, move-in", template_name: "Tenant move-in", template_version: 1, status: "in_progress", run_manager_id: B }}
      tasks={tasks}
      emailOf={new Map([
        [B, "manager.b@example.test"],
        [C, "manager.c@example.test"],
      ])}
      viewer={viewer}
      completeTask={async () => {}}
    />,
  );

/** Розмітка кожної секції: назва з заголовка й назви задач у порядку показу. */
const sectionsOf = (html: string) =>
  html
    .split('data-testid="run-section"')
    .slice(1)
    .map((part) => ({
      name: /<h2[^>]*>([^<]*)</.exec(part)?.[1],
      tasks: tasks.filter((t) => part.includes(`>${t.name}<`)).sort((x, y) => part.indexOf(`>${x.name}<`) - part.indexOf(`>${y.name}<`)).map((t) => t.name),
    }));
const markDoneFor = (html: string, id: string) => html.includes(`name="task_id" value="${id}"`);

describe("Сторінка запуску менеджера (рендер RunDetail)", () => {
  it("AC-TASK-12: дві групи — спершу «Before move-in» з 2 задачами, потім «Move-in day» з 3, задачі в порядку шаблону", () => {
    expect(sectionsOf(render({ id: B, role: "manager", email: "manager.b@example.test" }))).toEqual([
      { name: "Before move-in", tasks: ["Sign the lease agreement", "Inspect the apartment"] },
      { name: "Move-in day", tasks: ["Hand over the keys", "Order cleaning", "Record meter readings"] },
    ]);
  });

  it("AC-TASK-15: біля кожної задачі на сторінці — «required» або «optional»: 3 «required» і 2 «optional»", () => {
    const html = render({ id: B, role: "manager", email: "manager.b@example.test" });
    const labels = [...html.matchAll(/data-testid="task-required"[^>]*>([^<]*)</g)].map((m) => m[1]);
    expect(labels).toHaveLength(5);
    expect(labels.filter((l) => l === "required")).toHaveLength(3);
    expect(labels.filter((l) => l === "optional")).toHaveLength(2);
  });

  it("AC-TASK-18: менеджер C бачить «Mark as done» лише на своїй задачі, не на задачах менеджера B", () => {
    const html = render({ id: C, role: "manager", email: "manager.c@example.test" });
    expect(markDoneFor(html, "t2")).toBe(true);
    for (const id of ["t1", "t4", "t5", "t6"]) expect(markDoneFor(html, id)).toBe(false);
  });

  it("AC-TASK-18: менеджер запуску B бачить «Mark as done» на кожній задачі «to do»", () => {
    const html = render({ id: B, role: "manager", email: "manager.b@example.test" });
    for (const t of tasks) expect(markDoneFor(html, t.id)).toBe(true);
  });
});
