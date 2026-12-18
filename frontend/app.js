// Expense tracker frontend. Calls the API at /api, which Nginx forwards to Flask.

const API = "/api";
const money = new Intl.NumberFormat(undefined, { style: "currency", currency: "USD" });
const $ = (id) => document.getElementById(id);

let categories = [];
let categoryChart = null;
let monthChart = null;

async function api(path, options = {}) {
  const res = await fetch(API + path, {
    headers: { "Content-Type": "application/json" },
    ...options,
  });
  if (!res.ok) {
    let message = `Request failed (${res.status})`;
    try {
      const body = await res.json();
      message = body.fields ? Object.values(body.fields).join("; ") : body.error || message;
    } catch (_) { /* not JSON */ }
    throw new Error(message);
  }
  return res.status === 204 ? null : res;
}

function filters() {
  return { month: $("filter-month").value, category_id: $("filter-category").value };
}

function query(params) {
  const q = new URLSearchParams(Object.entries(params).filter(([, v]) => v));
  const s = q.toString();
  return s ? `?${s}` : "";
}

// ---------- loading ----------

async function loadCategories() {
  categories = await (await api("/categories")).json();
  const options = categories.map((c) => `<option value="${c.id}">${escapeHtml(c.name)}</option>`).join("");
  $("category").innerHTML = options;
  $("filter-category").innerHTML = `<option value="">All categories</option>${options}`;
}

async function loadExpenses() {
  const rows = await (await api("/expenses" + query(filters()))).json();
  $("expense-rows").innerHTML = rows.map((e) => `
    <tr>
      <td>${e.spent_on}</td>
      <td>${escapeHtml(e.category)}</td>
      <td class="num">${money.format(e.amount)}</td>
      <td>${escapeHtml(e.note || "")}</td>
      <td>
        <button type="button" class="link" data-edit="${e.id}">Edit</button>
        <button type="button" class="link danger" data-delete="${e.id}">Delete</button>
      </td>
    </tr>`).join("");
  $("empty").hidden = rows.length > 0;
}

async function loadSummary() {
  const month = filters().month;
  const res = await api("/summary" + query({ month }));
  $("cache-status").textContent = `Dashboard cache: ${res.headers.get("X-Cache") || "?"}`;
  const data = await res.json();

  $("period-label").textContent = month ? `(${month})` : "(all time)";
  $("period-total").textContent = money.format(data.total);

  const cats = data.by_category.filter((c) => c.total > 0);
  categoryChart = drawChart(categoryChart, "category-chart", "doughnut",
    cats.map((c) => c.name), cats.map((c) => c.total), { plugins: { legend: { position: "right" } } });

  monthChart = drawChart(monthChart, "month-chart", "bar",
    data.by_month.map((m) => m.month), data.by_month.map((m) => m.total),
    { plugins: { legend: { display: false } }, scales: { y: { beginAtZero: true } } });
}

function drawChart(existing, canvasId, type, labels, values, options) {
  if (existing) existing.destroy();
  return new Chart($(canvasId), {
    type,
    data: { labels, datasets: [{ label: "Spent", data: values }] },
    options: { maintainAspectRatio: false, ...options },
  });
}

async function refresh() {
  try {
    await Promise.all([loadExpenses(), loadSummary()]);
  } catch (err) {
    $("form-error").textContent = err.message;
  }
}

// ---------- form ----------

function resetForm() {
  $("expense-form").reset();
  $("expense-id").value = "";
  $("spent-on").value = localToday();
  $("form-title").textContent = "Add expense";
  $("submit-btn").textContent = "Add";
  $("cancel-edit").hidden = true;
  $("form-error").textContent = "";
}

async function startEdit(id) {
  const e = await (await api(`/expenses/${id}`)).json();
  $("expense-id").value = e.id;
  $("amount").value = e.amount;
  $("category").value = e.category_id;
  $("spent-on").value = e.spent_on;
  $("note").value = e.note || "";
  $("form-title").textContent = "Edit expense";
  $("submit-btn").textContent = "Save";
  $("cancel-edit").hidden = false;
  $("expense-form").scrollIntoView({ behavior: "smooth" });
}

async function submitForm(event) {
  event.preventDefault();
  const id = $("expense-id").value;
  const body = JSON.stringify({
    amount: $("amount").value,
    category_id: Number($("category").value),
    spent_on: $("spent-on").value,
    note: $("note").value,
  });
  try {
    await api(id ? `/expenses/${id}` : "/expenses", { method: id ? "PUT" : "POST", body });
    resetForm();
    await refresh();
  } catch (err) {
    $("form-error").textContent = err.message;
  }
}

async function onTableClick(event) {
  const editId = event.target.dataset.edit;
  const deleteId = event.target.dataset.delete;
  try {
    if (editId) await startEdit(editId);
    if (deleteId && confirm("Delete this expense?")) {
      await api(`/expenses/${deleteId}`, { method: "DELETE" });
      if ($("expense-id").value === deleteId) resetForm();
      await refresh();
    }
  } catch (err) {
    $("form-error").textContent = err.message;
  }
}

// Today's date in local time (toISOString() would give the UTC date).
function localToday() {
  const now = new Date();
  return new Date(now.getTime() - now.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// ---------- start ----------

document.addEventListener("DOMContentLoaded", async () => {
  $("expense-form").addEventListener("submit", submitForm);
  $("cancel-edit").addEventListener("click", resetForm);
  $("expense-rows").addEventListener("click", onTableClick);
  $("filter-month").addEventListener("change", refresh);
  $("filter-category").addEventListener("change", refresh);
  $("clear-filters").addEventListener("click", () => {
    $("filter-month").value = "";
    $("filter-category").value = "";
    refresh();
  });
  resetForm();
  try {
    await loadCategories();
  } catch (err) {
    $("form-error").textContent = `Could not reach the API: ${err.message}`;
    return;
  }
  refresh();
});
