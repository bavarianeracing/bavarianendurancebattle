const clock = document.querySelector(".countdown-clock");
const start = Date.parse(document.querySelector("[data-race-start]").dataset.raceStart);
const fields = [...clock.querySelectorAll("[data-countdown]")];
const secondsPerUnit = [86400, 3600, 60, 1];

function updateCountdown() {
  let seconds = Math.max(0, Math.ceil((start - Date.now()) / 1000));
  for (const [index, field] of fields.entries()) {
    const unit = secondsPerUnit[index];
    field.textContent = String(Math.floor(seconds / unit)).padStart(2, "0");
    seconds %= unit;
  }
  clock.hidden = Date.now() >= start;
}

updateCountdown();
if (!clock.hidden) {
  const interval = setInterval(() => {
    updateCountdown();
    if (clock.hidden) clearInterval(interval);
  }, 1000);
}
