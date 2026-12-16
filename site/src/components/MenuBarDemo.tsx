import type React from "react";
import { Stage, States, type Act } from "../kit";
import "./menubar-demo.css";

// One display. The pointer rests on the menu bar (Hidden appears), clicks
// the dot (Buried appears left of it), then clicks again (both hide together)
// and leaves.

type Reveal = "none" | "hidden" | "buried";
// The wallpaper and caption (scene) change a beat after the icons, so they
// don't compete with them.
type S = { reveal: Reveal; scene: 0 | 1 | 2 };
const BEAT = 500;

const initial: S = { reveal: "none", scene: 0 };
const POSTER: S = { reveal: "buried", scene: 2 };

const REST = { wide: { x: 420, y: 360 }, compact: { x: 170, y: 270 } };

// SF Symbols rendered at 16pt; sizes are their natural boxes in points.
const SYM = {
  wifi: [21, 17],
  battery: [28, 14],
  search: [20, 19],
  control: [20, 19],
  weather: [24, 20],
  music: [14, 19],
  timer: [20, 20],
  clip: [20, 21],
  keyboard: [24, 16],
} as const;

const FILE: Record<keyof typeof SYM, string> = {
  wifi: "wifi",
  battery: "battery.100percent",
  search: "magnifyingglass",
  control: "switch.2",
  weather: "cloud.sun",
  music: "music.note",
  timer: "timer",
  clip: "paperclip",
  keyboard: "keyboard",
};

function Sym({ name }: { name: keyof typeof SYM }) {
  const [w, h] = SYM[name];
  const url = `url(/sym/${FILE[name]}.png)`;
  return (
    <span
      className="mb-sym"
      style={{ width: `${w / 16}em`, height: `${h / 16}em`, WebkitMaskImage: url, maskImage: url }}
    />
  );
}

const CAPTIONS = [
  ["Just what", "you need."],
  ["Hover for", "the rest."],
  ["Click the dot", "for everything."],
];

async function script(a: Act<S>) {
  await a.wait(1600);

  // Rest on the menu bar: Hidden items appear in place.
  await a.move({ at: "hover", x: 0.5, y: 0.55 });
  await a.set({ reveal: "hidden" });
  await a.wait(BEAT);
  await a.set({ scene: 1 });
  await a.wait(2200);

  // Click the dot: Buried items and the divider appear left of Hidden.
  await a.move({ at: "dot", x: 0.62, y: 0.68 });
  await a.wait(250);
  await a.click();
  await a.set({ reveal: "buried" });
  await a.wait(BEAT);
  await a.set({ scene: 2 });
  await a.wait(2400);

  // Click the dot again: Hidden and Buried hide together, and hover stays
  // quiet until the pointer leaves the bar.
  await a.click();
  await a.set({ reveal: "none" });
  await a.wait(BEAT);
  await a.set({ scene: 0 });
  await a.wait(200);
  await a.move(REST);
  await a.wait(1400);
}

export default function MenuBarDemo() {
  return (
    <Stage
      width={1120}
      height={680}
      compact={{ below: 720, width: 358, height: 400 }}
      initial={initial}
      poster={POSTER}
      script={script}
      cursor={{ at: REST, style: "large" }}
      unframed
      className="mb"
    >
      {(s, _rect, layout) => {
        const showHidden = s.reveal !== "none";
        const showBuried = s.reveal === "buried";
        const step = s.scene;
        return (
          <div className="mb-display" data-step={step}>
            <div className="mb-bezel">
            <div className="mb-screen">
              <div className="mb-island" />
              <div className="mb-wall" data-wall="0" data-on={step === 0} />
              <div className="mb-wall" data-wall="1" data-on={step === 1} />
              <div className="mb-wall" data-wall="2" data-on={step === 2} />

              <div className="mb-bar">
                <div className="mb-bar-space" data-target="bar" />
                <div className="mb-group" data-open={showBuried}>
                  <Sym name="clip" />
                  <Sym name="keyboard" />
                  <span className="mb-divider" />
                </div>
                <div className="mb-group" data-open={showHidden}>
                  <Sym name="weather" />
                  <Sym name="music" />
                  <Sym name="timer" />
                </div>
                <span className="mb-item mb-dot-hit" data-target="dot">
                  <span className="mb-dot" data-filled={!showHidden} />
                </span>
                <Sym name="wifi" />
                {/* Phones are too narrow for these and Buried. */}
                {layout === "wide" && (
                  <>
                    <Sym name="battery" />
                    <Sym name="search" />
                    <Sym name="control" />
                  </>
                )}
                <span className="mb-clock">{layout === "wide" ? "Thu 6 May  9:41 AM" : "9:41 AM"}</span>
              </div>

              <div className="mb-hover" data-target="hover" />

              <div className="mb-caption">
                <States
                  value={String(step) as "0" | "1" | "2"}
                  align="end"
                  states={Object.fromEntries(
                    CAPTIONS.map(([l1, l2], i) => [String(i), <span className="mb-cap">{l1}<br />{l2}</span>]),
                  ) as Record<"0" | "1" | "2", React.ReactNode>}
                />
              </div>
            </div>
            </div>
          </div>
        );
      }}
    </Stage>
  );
}
