"use strict";

const byId = id => document.getElementById(id);
const status = text => { byId("status").textContent = text; };
let snapshot;
let dirty = false;
let busy = false;

async function request(path, body) {
  const controller = new AbortController();
  const options = { cache: "no-store", signal: controller.signal };
  if (body !== undefined) {
    options.method = "POST";
    options.headers = { "Content-Type": "application/json" };
    if (snapshot && path !== "/pair") options.headers["X-CSRF-Token"] = snapshot.csrf;
    options.body = JSON.stringify(body);
  }
  const timeout = setTimeout(() => controller.abort(), 4000);
  try {
    const response = await fetch(path, options);
    if (!response.ok) {
      const error = new Error({
        400: "The clock rejected these values.",
        401: "Pair again to reconnect.",
        403: "Pairing failed. Check the code or wait one minute.",
        409: "Settings changed on the clock. Reload before saving."
      }[response.status] || "The clock could not complete the request.");
      error.status = response.status;
      throw error;
    }
    return response.status === 204 ? null : await response.json();
  } finally {
    clearTimeout(timeout);
  }
}

function element(tag, text) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  return node;
}

function label(title, input) {
  const node = element("label", title + " ");
  node.append(input);
  return node;
}

function stationOptions(select, stations, selected, emptyTitle) {
  select.replaceChildren();
  for (const station of [{ id: "", name: emptyTitle }, ...stations]) {
    const option = element("option", station.name);
    option.value = station.id;
    select.append(option);
  }
  select.value = selected || "";
}

function input(type, value, min, max) {
  const node = element("input");
  node.type = type;
  node.value = value;
  if (min !== undefined) {
    node.min = min;
    node.max = max;
    node.required = true;
  }
  return node;
}

function addAlarm(alarm) {
  const row = element("div");
  row.className = "alarm";
  row.dataset.id = alarm ? alarm.id : randomID();
  const time = input("time", alarm ? [alarm.hour, alarm.minute].map(n => String(n).padStart(2, "0")).join(":") : "07:00");
  time.required = true;
  const enabled = input("checkbox", "");
  enabled.checked = alarm ? alarm.enabled : true;
  const days = element("div");
  days.className = "days";
  [2, 3, 4, 5, 6, 7, 1].forEach((day, index) => {
    const check = input("checkbox", day);
    check.checked = alarm ? alarm.weekdays.includes(day) : false;
    days.append(label(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][index], check));
  });
  const station = element("select");
  stationOptions(station, snapshot.stations, alarm && alarm.stationID, "Current station or WBUR");
  const fade = input("number", alarm ? alarm.fade : 30, 0, 120);
  const snooze = input("number", alarm ? alarm.snooze : 9, 1, 30);
  const remove = element("button", "Delete alarm");
  remove.type = "button";
  remove.onclick = () => { dirty = true; row.remove(); };
  row.append(label("Time", time), label("Enabled", enabled), element("p", "Repeat days (none selected means daily)"),
    days, label("Alarm station", station), label("Fade seconds", fade), label("Snooze minutes", snooze), remove);
  row.read = () => {
    const [hour, minute] = time.value.split(":").map(Number);
    const weekdays = [...days.querySelectorAll("input:checked")].map(check => Number(check.value));
    return { id: row.dataset.id, hour, minute, enabled: enabled.checked, weekdays, stationID: station.value || null,
      fade: fade.valueAsNumber, snooze: snooze.valueAsNumber };
  };
  byId("alarms").append(row);
}

function randomID() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = [...bytes].map(byte => byte.toString(16).padStart(2, "0")).join("");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

function render(next) {
  byId("pair").hidden = true;
  byId("controls").hidden = false;
  byId("remaining").textContent = next.sleepMinutes ? next.sleepMinutes + " min remaining" : "Timer off";
  byId("playback").textContent = next.ringing ? "Alarm ringing" : next.playing ? "Radio active" : "Radio stopped";
  byId("ringing").hidden = !next.ringing;
  byId("snooze-alarm").disabled = !next.canSnooze;
  byId("play").disabled = next.ringing || !next.settings.stationID;
  byId("stop").disabled = next.ringing || !next.playing;
  document.body.dataset.theme = next.settings.theme;
  if (dirty) return;
  const sameForm = snapshot && next.settings.revision === snapshot.settings.revision &&
    JSON.stringify(next.stations) === JSON.stringify(snapshot.stations);
  snapshot = next;
  if (sameForm) return;
  const settings = next.settings;
  stationOptions(byId("station"), next.stations, settings.stationID, "No station selected");
  byId("volume").value = Math.round(settings.volume * 100);
  byId("brightness").value = Math.round(settings.brightness * 100);
  byId("format").checked = settings.twentyFourHour;
  byId("theme").value = settings.theme;
  byId("alarms").replaceChildren();
  settings.alarms.forEach(addAlarm);
}

async function refresh() {
  try {
    const next = await request("/state");
    render(next);
    status(dirty && snapshot.settings.revision !== next.settings.revision ?
      "The clock has newer settings. Reload before saving." : "Clock online");
  } catch (error) {
    if (error.status === 401) {
      if (!dirty) snapshot = undefined;
      byId("pair").hidden = false;
      byId("controls").hidden = true;
      status("Pair with the clock");
    } else {
      status("Clock unavailable. Keep RadioClock open and check Wi-Fi.");
    }
  }
}

async function act(work) {
  if (busy) return;
  busy = true;
  try { await work(); } catch (error) { status(error.message); }
  finally { busy = false; }
}

byId("pair").onsubmit = event => {
  event.preventDefault();
  act(async () => {
    await request("/pair", { code: byId("code").value });
    byId("code").value = "";
    snapshot = undefined;
    dirty = false;
    await refresh();
  });
};
byId("settings").oninput = () => { dirty = true; };
byId("settings").onsubmit = event => {
  event.preventDefault();
  act(async () => {
    await request("/settings", {
      revision: snapshot.settings.revision,
      brightness: Number(byId("brightness").value) / 100,
      volume: Number(byId("volume").value) / 100,
      twentyFourHour: byId("format").checked,
      theme: byId("theme").value,
      stationID: byId("station").value || null,
      alarms: [...byId("alarms").children].map(row => row.read())
    });
    dirty = false;
    await refresh();
  });
};
byId("add").onclick = () => {
  if (byId("alarms").children.length >= 48) return status("The alarm limit is 48.");
  dirty = true;
  addAlarm();
};
byId("reload").onclick = () => act(async () => { dirty = false; snapshot = undefined; await refresh(); });
byId("play").onclick = () => act(async () => { await request("/command", { action: "play" }); await refresh(); });
byId("stop").onclick = () => act(async () => { await request("/command", { action: "stop" }); await refresh(); });
for (const action of ["snooze-alarm", "stop-alarm"]) {
  byId(action).onclick = () => act(async () => { await request("/command", { action }); await refresh(); });
}
byId("sleep").onsubmit = event => {
  event.preventDefault();
  act(async () => {
    await request("/command", { action: "sleep", minutes: byId("minutes").valueAsNumber });
    await refresh();
  });
};

act(refresh);
setInterval(() => act(refresh), 5000);
