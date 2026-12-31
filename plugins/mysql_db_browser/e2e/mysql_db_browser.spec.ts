import { test, expect, type Locator, type Page, type Route } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"
import { waitForPluginEnabled } from "../../../e2e/support/plugins"
import { expectNativePluginSurface } from "../../../e2e/support/pluginNativeUi"

// The post-enable assertion below asks for 60s, which the default 30s *test*
// budget made unreachable -- the test died at 30s whatever the assertion said.
test.slow()

const DATABASE_NAME = "app_production"
const TABLE_NAME = "users"

// The preview sandbox has no reachable external MySQL server, so a real
// connection would only ever exercise the (already-covered) connection-error
// path. Route interception stands in for that server, letting this spec
// exercise the real "list connections -> browse databases -> browse tables"
// path end to end while staying deterministic.
async function mockSchemaBrowsing(page: Page) {
  await page.route((url) => url.pathname.includes("/api/v1/app/admin/mysql_connections"), async (route) => {
    const segments = new URL(route.request().url()).pathname.split("/").filter(Boolean)
    const rest = segments.slice(segments.indexOf("mysql_connections") + 2)

    if (rest[0] === "query" && route.request().method() === "POST") {
      await fulfillQuery(route)
      return
    }

    if (rest[0] !== "schema") {
      await route.continue()
      return
    }

    if (rest.length === 1) {
      await route.fulfill({
        json: {
          available: true,
          generated_at: "2026-01-01T00:00:00Z",
          databases: [
            { name: DATABASE_NAME, system_schema: false, default_character_set: "utf8mb4", default_collation: "utf8mb4_general_ci" },
            { name: "information_schema", system_schema: true, default_character_set: "utf8", default_collation: "utf8_general_ci" }
          ]
        }
      })
      return
    }

    if (rest[2] === "query_builder") {
      await route.fulfill({ json: { available: true, columns: ["id"], rows: [[1]], row_count: 1, statement: "SELECT id FROM users", filter_schema: [] } })
      return
    }

    if (rest.length === 3 && rest[2] === "tables") {
      await route.fulfill({
        json: {
          available: true,
          generated_at: "2026-01-01T00:00:00Z",
          database: DATABASE_NAME,
          system_schema: false,
          truncated: false,
          tables: [
            { name: TABLE_NAME, type: "BASE TABLE", engine: "InnoDB", approximate_row_count: 2, data_length_bytes: 16384, index_length_bytes: 16384, created_at: null, updated_at: null, comment: null }
          ]
        }
      })
      return
    }

    if (rest.length === 5 && rest[2] === "tables" && rest[4] === "content") {
      await route.fulfill({
        json: {
          available: true,
          statement: `SELECT * FROM \`${DATABASE_NAME}\`.\`${TABLE_NAME}\` LIMIT 51`,
          read_only: true,
          columns: ["id", "email"],
          rows: [[1, "demo@syrus.local"]],
          row_count: 1,
          truncated: false,
          duration_ms: 3,
          generated_at: "2026-01-01T00:00:00Z",
          filter_schema: [],
          filter: null,
          page: 1,
          per_page: 50,
          has_more: false
        }
      })
      return
    }

    if (rest.length === 4 && rest[2] === "tables" && rest[3] === TABLE_NAME) {
      await route.fulfill({
        json: {
          database: DATABASE_NAME,
          table: TABLE_NAME,
          system_schema: false,
          generated_at: "2026-01-01T00:00:00Z",
          info: {
            available: true,
            type: "BASE TABLE",
            engine: "InnoDB",
            approximate_row_count: 2,
            data_length_bytes: 16384,
            index_length_bytes: 16384,
            auto_increment: 3,
            created_at: null,
            updated_at: null,
            collation: "utf8mb4_general_ci",
            comment: null
          },
          columns: {
            available: true,
            truncated: false,
            rows: [
              { name: "id", column_type: "bigint", data_type: "bigint", nullable: false, key: "PRI", default: null, extra: "auto_increment", character_max_length: null, numeric_precision: 19, numeric_scale: 0, comment: null },
              { name: "email", column_type: "varchar(255)", data_type: "varchar", nullable: false, key: "UNI", default: null, extra: null, character_max_length: 255, numeric_precision: null, numeric_scale: null, comment: null }
            ]
          },
          indexes: { available: true, truncated: false, rows: [{ name: "PRIMARY", unique: true, type: "BTREE", columns: [ "id" ] }] },
          foreign_keys: { available: true, truncated: false, rows: [] }
        }
      })
      return
    }

    await route.continue()
  })
}

// The Query tab posts raw SQL through the same guardrailed QueryExecutor as
// the Content tab's grid. A SELECT gets rows back; anything else gets the
// server's real 403 write_not_allowed rejection -- this is the exact
// enforcement the second half of this spec asserts, so the mock mirrors
// QueryExecutor#execute's read_only_statement? branch rather than always
// succeeding.
async function fulfillQuery(route: Route) {
  const body = route.request().postDataJSON() as { mysql_query?: { sql?: string } }
  const sql = body.mysql_query?.sql ?? ""

  if (/^\s*select/i.test(sql)) {
    await route.fulfill({
      json: {
        available: true,
        statement: sql,
        read_only: true,
        columns: ["id", "email"],
        rows: [[1, "demo@syrus.local"]],
        row_count: 1,
        truncated: false,
        duration_ms: 3,
        generated_at: "2026-01-01T00:00:00Z"
      }
    })
    return
  }

  await route.fulfill({
    status: 403,
    json: {
      error: {
        code: "write_not_allowed",
        message: "This connection is read-only. Enable write access on the connection to run non-SELECT statements."
      }
    }
  })
}

test("DB Browser lists connections, databases, and tables read-only with no write-action UI", async ({ page }) => {
  const connectionLabel = `Reporting replica ${Date.now()}`

  await signInAsDemo(page)
  await mockSchemaBrowsing(page)

  await enablePlugin(page, "DB Browser", "mysql_db_browser")

  await page.goto("/db_browser")
  await expect(page.getByRole("heading", { name: "DB Browser" })).toBeVisible()
  await expectNativePluginSurface(page, "DB Browser")

  await page.getByRole("button", { name: "Add", exact: true }).click()
  const formDialog = page.getByRole("dialog")
  await expect(formDialog.getByRole("heading", { name: "Add connection" })).toBeVisible()

  const labelInput = formDialog.getByLabel("Label", { exact: true })
  await expect(labelInput).toHaveAccessibleName("Label")
  await formDialog.getByText("Label", { exact: true }).click()
  await expect(labelInput).toBeFocused()
  await expect(formDialog.getByLabel("Allow agentic query access")).toBeVisible()
  await expect(formDialog.getByText("Lets workflow and chat agents browse this connection's schema and run queries against it")).toBeVisible()

  await labelInput.fill(connectionLabel)
  await formDialog.getByLabel("Host", { exact: true }).fill("127.0.0.1")
  await formDialog.getByLabel("Port", { exact: true }).fill("3306")
  await formDialog.getByLabel("Username", { exact: true }).fill("reporting")
  await formDialog.getByLabel("Password", { exact: true }).fill("not-a-real-password")
  const createRequest = page.waitForRequest((request) => (
    request.method() === "POST" &&
    new URL(request.url()).pathname === "/api/v1/app/admin/mysql_connections"
  ))
  await formDialog.getByRole("button", { name: "Add connection", exact: true }).click()
  await expect(formDialog).not.toBeVisible()
  expect((await createRequest).postDataJSON()).toEqual({
    mysql_connection: {
      label: connectionLabel,
      host: "127.0.0.1",
      port: 3306,
      username: "reporting",
      default_database: "",
      agentic_access_enabled: false,
      allow_writes: false,
      credential_scope_type: "user",
      password: "not-a-real-password"
    }
  })

  const connectionRow = page.getByRole("row", { name: new RegExp(connectionLabel) })
  await expect(connectionRow).toBeVisible()
  await expect(connectionRow.getByText("Read-only")).toBeVisible()
  await expectDataTableWithOverflow(page.getByRole("table").filter({ has: connectionRow }))
  await expect(page.getByRole("columnheader", { name: "Connection" })).toBeVisible()
  await expect(page.getByRole("columnheader", { name: "Actions" })).toBeVisible()

  await test.step("the confirmation carries the Delete button's danger color", async () => {
    const remove = connectionRow.getByRole("button", { name: "Delete" })
    const danger = await remove.evaluate((button) => getComputedStyle(button).backgroundColor)
    await remove.click()
    const dialog = page.getByRole("dialog", { name: new RegExp(connectionLabel) })
    await expect(dialog.getByRole("button", { name: "Confirm" })).toHaveCSS("background-color", danger)
    await dialog.getByRole("button", { name: "Cancel" }).click()
    await expect(dialog).toBeHidden()
  })

  await connectionRow.getByRole("button", { name: "Connect" }).click()
  await expect(page.getByRole("heading", { name: `Browsing ${connectionLabel}` })).toBeVisible()

  const schemaTree = page.getByRole("navigation", { name: "Databases and tables" })
  await expect(schemaTree.getByText(DATABASE_NAME)).toBeVisible()
  await expect(schemaTree.getByText("information_schema")).toBeVisible()
  await expect(schemaTree.getByText("System")).toBeVisible()

  await test.step("mobile headings and tabs are inset while the schema tree stays flush", async () => {
    const desktop = page.viewportSize()!
    await page.setViewportSize({ width: 390, height: 844 })
    const main = page.getByRole("main", { name: "DB Browser" })
    const left = (locator: Locator) => locator.evaluate((element) => element.getBoundingClientRect().left)
    await expect.poll(async () => (await left(schemaTree)) - (await left(main))).toBe(0)
    expect(await left(page.getByRole("heading", { name: `Browsing ${connectionLabel}` }))).toBeGreaterThan(await left(schemaTree))
    expect(await left(page.getByRole("tab", { name: "Browse" }))).toBeGreaterThan(await left(schemaTree))
    await page.setViewportSize(desktop)
  })

  await schemaTree.getByRole("button", { name: DATABASE_NAME, exact: true }).click()
  await schemaTree.getByRole("button", { name: TABLE_NAME }).click()

  // Content tab is the default view for a selected table: real row data,
  // sortable columns, pagination -- no way to edit or delete a row.
  await expect(page.getByRole("cell", { name: "demo@syrus.local" })).toBeVisible()
  await expect(page.getByRole("button", { name: /insert row|delete row|update row|save changes/i })).toHaveCount(0)

  await test.step("wide and tall results scroll inside the grid without displacing navigation", async () => {
    const content = page.getByRole("region", { name: "Table content" })
    const table = content.getByRole("table")
    const tabs = page.getByRole("tab", { name: "Content" })
    const before = await tabs.boundingBox()
    // Force overflow independently of the sample values and font metrics.
    await table.evaluate((element) => {
      element.style.minWidth = "200vw"
      element.style.minHeight = "200vh"
    })
    await expect.poll(() => table.evaluate((element) => {
      for (let box = element.parentElement; box && box !== document.body; box = box.parentElement) {
        if (!/auto|scroll/.test(getComputedStyle(box).overflowX)) continue
        box.scrollTo(100, 100)
        return box.scrollLeft > 0 && box.scrollTop > 0 && box.getBoundingClientRect().right <= window.innerWidth
      }
      return false
    })).toBe(true)
    await expect(tabs).toBeInViewport()
    expect(await tabs.boundingBox()).toEqual(before)
    await expect(schemaTree).toBeInViewport()
    await expect(schemaTree).toHaveCSS("overflow-y", /auto|scroll/)
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  })

  await page.getByRole("tab", { name: "Structure" }).click()
  await expectDataTableWithOverflow(page.getByRole("table").filter({ has: page.getByRole("cell", { name: "UNI", exact: true }) }))
  await expect(page.getByRole("columnheader", { name: "Name" })).toBeVisible()
  await expect(page.getByRole("cell", { name: "email", exact: true })).toBeVisible()
  await expect(page.getByRole("cell", { name: "UNI", exact: true })).toBeVisible()
  await expect(page.getByRole("button", { name: /insert row|delete row|update row|save changes/i })).toHaveCount(0)

  await test.step("each query panel can scroll within the browser", async () => {
    for (const [tab, region] of [["Query Builder", "No-code query builder"], ["Live", "Live diagnostics"], ["Query", "SQL query"]]) {
      await page.getByRole("tab", { name: tab, exact: true }).click()
      const panel = page.getByRole("region", { name: region })
      await expect(panel).toBeInViewport()
      await expect(panel).toHaveCSS("overflow-y", /auto|scroll/)
    }
  })
  await expect(page.getByText("This connection is read-only by default; non-SELECT statements are rejected unless write access is enabled.")).toBeVisible()
  await expect(page.getByRole("button", { name: /insert row|delete row|update row|save changes/i })).toHaveCount(0)

  // A read-only SELECT runs and renders its rows in the same results grid.
  await page.getByLabel("SQL statement").fill(`SELECT * FROM ${TABLE_NAME} LIMIT 1`)
  await page.getByRole("button", { name: "Run query" }).click()
  await expect(page.getByRole("cell", { name: "demo@syrus.local" })).toBeVisible()

  // A write statement against a read-only connection is rejected -- here,
  // server-side by QueryExecutor#execute (mocked as the real 403 it returns)
  // -- and the UI surfaces the rejection instead of pretending it ran.
  await page.getByLabel("SQL statement").fill(`DELETE FROM ${TABLE_NAME} WHERE id = 1`)
  await page.getByRole("button", { name: "Run query" }).click()
  await expect(page.getByRole("alert")).toHaveText("This connection is read-only. Enable write access on the connection to run non-SELECT statements.")
  await expect(page.getByRole("button", { name: /insert row|delete row|update row|save changes/i })).toHaveCount(0)
})

async function expectDataTableWithOverflow(table: Locator) {
  await expect(table).toBeVisible()
  await expect.poll(() => table.evaluate((element) => {
    for (let box = element.parentElement; box && box !== document.body; box = box.parentElement) {
      if (/auto|scroll/.test(getComputedStyle(box).overflowX)) return true
    }
    return false
  })).toBe(true)
}

async function enablePlugin(page: Page, heading: string, plugin: string) {
  await page.goto("/admin/plugins")
  // By heading, not by any text in the card: a plugin's card lists the
  // plugins that depend on it ("Required by: tailscale, git_mirror"), so a
  // loose text match now resolves to two cards.
  const pluginCard = page.getByRole("region", { name: "Registered plugins" })
    .getByRole("article")
    .filter({ has: page.getByRole("heading", { name: heading, exact: true }) })
  await expect(pluginCard).toBeVisible()
  const enableButton = pluginCard.getByRole("button", { name: "Enable" })
  if (await enableButton.isVisible()) {
    await enableButton.click()
    // Enabling navigates to the plugin's own page (/admin/plugins/<name>); it
    // does not reload the list. So the card locator above cannot resolve any
    // more -- assert on the page we actually land on. `pluginCard` is not used
    // past this block.
    await waitForPluginEnabled(page, plugin)
    return true
  }
  return false
}

test("expanded DB Browser cards adapt the metadata grid and reveal cell controls on hover and focus", async ({ page }) => {
  await signInAsDemo(page)
  await enablePlugin(page, "DB Browser", "mysql_db_browser")
  const enabledCatalog = await enablePlugin(page, "Syrus Dev", "syrus_dev")
  try {
    await checkExpandedCards(page)
  } finally {
    if (enabledCatalog) {
      await page.goto("/admin/plugins/syrus_dev")
      await page.getByRole("button", { name: "Disable", exact: true }).click()
      await expect(page.getByRole("button", { name: "Enable", exact: true })).toBeVisible()
    }
  }
})

async function checkExpandedCards(page: Page) {
  await page.goto("/admin/tool_cards?tool_name=mysql_db_browser_list_connections&tool=mysql_db_browser_list_connections&example=connections_with_access_modes")
  const connections = page.getByRole("region", { name: /mysql db browser list connections/i })
  await expect(connections).toBeVisible()
  await connections.getByRole("group").getByText(/mysql db browser list connections/i).click()
  const id = connections.getByText("Connection ID", { exact: true }).first()
  const database = connections.getByText("Default database", { exact: true }).first()
  await expect(id).toBeVisible()
  await expect(database).toBeVisible()
  const top = (locator: Locator) => locator.evaluate((element) => element.getBoundingClientRect().top)
  await expect.poll(async () => (await top(database)) - (await top(id))).toBe(0)
  await page.setViewportSize({ width: 390, height: 844 })
  await expect.poll(async () => (await top(database)) - (await top(id))).toBeGreaterThan(0)

  await page.setViewportSize({ width: 1280, height: 800 })
  await page.goto("/admin/tool_cards?tool_name=mysql_db_browser_execute_query&tool=mysql_db_browser_execute_query&example=select_rows")
  const query = page.getByRole("region", { name: /mysql db browser execute query/i })
  await expect(query).toBeVisible()
  await query.getByRole("group").getByText(/mysql db browser execute query/i).click()
  const cell = query.getByRole("cell", { name: /high/ })
  const copy = cell.getByRole("button", { name: "Copy code" })
  await expect(copy).toBeAttached()
  const opacity = () => copy.evaluate((button) => {
    let value = 1
    for (let node: Element | null = button; node; node = node.parentElement) value *= Number(getComputedStyle(node).opacity)
    return value
  })
  await page.mouse.move(0, 0)
  await expect.poll(opacity).toBe(0)
  await cell.hover()
  await expect.poll(opacity).toBe(1)
  await page.mouse.move(0, 0)
  await expect.poll(opacity).toBe(0)
  await copy.focus()
  await expect.poll(opacity).toBe(1)
  await expect(cell).toHaveCSS("border-bottom-style", "solid")
  await expect(cell).not.toHaveCSS("border-bottom-width", "0px")
  expect(await cell.getByText("high", { exact: true }).evaluate((value) => {
    for (let node = value.parentElement; node && node.tagName !== "TD"; node = node.parentElement) {
      const style = getComputedStyle(node)
      if (style.borderWidth !== "0px" || style.borderRadius !== "0px" || style.backgroundColor !== "rgba(0, 0, 0, 0)") return false
    }
    return true
  })).toBe(true)
}
