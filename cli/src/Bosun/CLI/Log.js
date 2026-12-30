// The local time to the second, `2026-12-30 10:19:05`: the node twin of
// Log.erl.
const two = (n) => String(n).padStart(2, "0");

export const stamp = () => {
  const d = new Date();
  return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ` +
    `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
};
