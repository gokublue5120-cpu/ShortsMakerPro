import json
import os
import tempfile
import threading
import wave
import tkinter as tk
from tkinter import filedialog, messagebox
import customtkinter as ctk
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter
from proglog import ProgressBarLogger

try:
    from moviepy import (
        VideoFileClip, AudioFileClip, ColorClip, ImageClip,
        CompositeVideoClip, CompositeAudioClip, concatenate_videoclips
    )
    MOVIEPY_V2 = True
except ImportError:
    from moviepy.editor import (
        VideoFileClip, AudioFileClip, ColorClip, ImageClip,
        CompositeVideoClip, CompositeAudioClip, concatenate_videoclips
    )
    MOVIEPY_V2 = False

W, H = 1080, 1920  # YouTube Shorts vertical size

# Theme colors
BG_COLOR = "#000000"
CARD_COLOR = "#0B1120"
BTN_BG = "#3B82F6"
BTN_HOVER = "#2563EB"
BTN_FG = "#000000"
TEXT_COLOR = "#FFFFFF"
MUTED_TEXT = "#94A3B8"

COLOR_MAP = {
    "White": (255, 255, 255, 255),
    "Yellow": (255, 230, 0, 255),
    "Cyan": (56, 189, 248, 255),
    "Lime": (74, 222, 128, 255),
    "Pink": (244, 114, 182, 255),
}

POS_MAP = {
    "Lower Third": 0.72,
    "Center": 0.48,
    "Upper Third": 0.24,
}


class RenderCancelled(Exception):
    pass


class AppProgressLogger(ProgressBarLogger):
    def __init__(self, on_progress, cancel_event):
        super().__init__()
        self.on_progress = on_progress
        self.cancel_event = cancel_event

    def bars_callback(self, bar, attr, value, old_value=None):
        if self.cancel_event.is_set():
            raise RenderCancelled("Export cancelled by user.")
        total = self.bars[bar].get("total")
        if total and total > 0:
            self.on_progress(min(1.0, value / total))


def set_volume(audio_clip, factor):
    if MOVIEPY_V2:
        return audio_clip.with_volume_scaled(factor)
    return audio_clip.volumex(factor)


def load_wav_as_float32(wav_path):
    """Reads a 16kHz WAV file directly into a mono float32 array (bypasses PyAV)."""
    with wave.open(wav_path, "rb") as wf:
        n_channels = wf.getnchannels()
        frames = wf.readframes(wf.getnframes())
    audio_np = np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0
    if n_channels > 1:
        audio_np = audio_np.reshape(-1, n_channels).mean(axis=1)
    return audio_np


def format_clip_for_shorts(clip, crop_to_fill=True):
    target_ratio = W / H
    clip_ratio = clip.w / clip.h

    if crop_to_fill:
        if clip_ratio > target_ratio:
            clip = clip.resized(height=H) if MOVIEPY_V2 else clip.resize(height=H)
        else:
            clip = clip.resized(width=W) if MOVIEPY_V2 else clip.resize(width=W)

        if MOVIEPY_V2:
            return clip.cropped(x_center=clip.w / 2, y_center=clip.h / 2, width=W, height=H)
        return clip.crop(x_center=clip.w / 2, y_center=clip.h / 2, width=W, height=H)
    else:
        if clip_ratio > target_ratio:
            clip = clip.resized(width=W) if MOVIEPY_V2 else clip.resize(width=W)
        else:
            clip = clip.resized(height=H) if MOVIEPY_V2 else clip.resize(height=H)

        bg = ColorClip(size=(W, H), color=(0, 0, 0), duration=clip.duration)
        centered = clip.with_position("center") if MOVIEPY_V2 else clip.set_position("center")
        return CompositeVideoClip([bg, centered])


def make_word_subtitle_clip(word, start, end, color_rgba, font_size, y_ratio):
    try:
        font = ImageFont.truetype("C:/Windows/Fonts/arialbd.ttf", int(font_size))
    except OSError:
        font = ImageFont.load_default()

    dummy = ImageDraw.Draw(Image.new("RGBA", (10, 10)))
    bbox = dummy.textbbox((0, 0), word, font=font, stroke_width=3)
    text_w = bbox[2] - bbox[0]
    text_h = bbox[3] - bbox[1]

    pad = 28
    box_w = text_w + pad * 2
    box_h = text_h + pad * 2
    x = pad - bbox[0]
    y = pad - bbox[1]

    shadow_img = Image.new("RGBA", (box_w, box_h), (0, 0, 0, 0))
    shadow_draw = ImageDraw.Draw(shadow_img)
    shadow_draw.text((x + 3, y + 6), word, font=font, fill=(0, 0, 0, 200))
    shadow_img = shadow_img.filter(ImageFilter.GaussianBlur(radius=4))

    text_img = Image.new("RGBA", (box_w, box_h), (0, 0, 0, 0))
    text_draw = ImageDraw.Draw(text_img)
    text_draw.text(
        (x, y), word, font=font,
        fill=color_rgba,
        stroke_width=3, stroke_fill=(0, 0, 0, 220)
    )

    combined = Image.alpha_composite(shadow_img, text_img)
    duration = max(0.06, end - start)
    y_pos = int(H * y_ratio)

    clip = ImageClip(np.array(combined))
    if MOVIEPY_V2:
        return clip.with_start(start).with_duration(duration).with_position(("center", y_pos))
    return clip.set_start(start).set_duration(duration).set_position(("center", y_pos))


class ShortsMakerPro(ctk.CTk):
    def __init__(self):
        super().__init__()
        ctk.set_appearance_mode("dark")

        self.title("ShortsMaker Pro")
        self.geometry("620x780")
        self.resizable(False, False)
        self.configure(fg_color=BG_COLOR)

        self.video_paths = []
        self.audio_path = ""
        self.cancel_event = threading.Event()

        self.crop_var = tk.BooleanVar(value=True)
        self.keep_vid_audio_var = tk.BooleanVar(value=True)
        self.subtitles_var = tk.BooleanVar(value=True)
        self.review_subs_var = tk.BooleanVar(value=True)

        self.build_ui()

    def make_btn(self, parent, text, command, width=140, height=34):
        return ctk.CTkButton(
            parent, text=text, command=command, width=width, height=height,
            fg_color=BTN_BG, hover_color=BTN_HOVER, text_color=BTN_FG,
            font=ctk.CTkFont(family="Segoe UI", size=12, weight="bold"),
            corner_radius=8
        )

    def build_ui(self):
        # Header with YouTube Logo + Blue Title
        header = ctk.CTkFrame(self, fg_color=BG_COLOR)
        header.pack(pady=(14, 6))

        logo = tk.Canvas(header, width=48, height=34, bg=BG_COLOR, highlightthickness=0)
        logo.pack(side="left", padx=(0, 10))
        x1, y1, x2, y2, r = 2, 2, 46, 32, 8
        red = "#FF0000"
        logo.create_rectangle(x1 + r, y1, x2 - r, y2, fill=red, outline="")
        logo.create_rectangle(x1, y1 + r, x2, y2 - r, fill=red, outline="")
        logo.create_oval(x1, y1, x1 + 2 * r, y1 + 2 * r, fill=red, outline="")
        logo.create_oval(x2 - 2 * r, y1, x2, y1 + 2 * r, fill=red, outline="")
        logo.create_oval(x1, y2 - 2 * r, x1 + 2 * r, y2, fill=red, outline="")
        logo.create_oval(x2 - 2 * r, y2 - 2 * r, x2, y2, fill=red, outline="")
        logo.create_polygon(19, 9, 19, 25, 33, 17, fill="#FFFFFF", outline="")

        ctk.CTkLabel(
            header, text="YouTube Shorts Maker Pro",
            text_color=BTN_BG, font=ctk.CTkFont(family="Segoe UI", size=22, weight="bold")
        ).pack(side="left")

        # Presets Row
        preset_bar = ctk.CTkFrame(self, fg_color=BG_COLOR)
        preset_bar.pack(pady=(0, 8))
        self.make_btn(preset_bar, "Save Template Preset", self.save_preset, width=170, height=28).pack(side="left", padx=6)
        self.make_btn(preset_bar, "Load Template Preset", self.load_preset, width=170, height=28).pack(side="left", padx=6)

        # Card 1: Video Clips & Reordering
        clips_card = ctk.CTkFrame(self, fg_color=CARD_COLOR, corner_radius=12)
        clips_card.pack(fill="x", padx=24, pady=6)

        ctk.CTkLabel(
            clips_card, text="1. Video Clips (played in order)",
            text_color=TEXT_COLOR, font=ctk.CTkFont(size=13, weight="bold")
        ).pack(anchor="w", padx=14, pady=(10, 4))

        list_row = ctk.CTkFrame(clips_card, fg_color="transparent")
        list_row.pack(fill="x", padx=14, pady=(0, 10))

        self.clip_listbox = tk.Listbox(
            list_row, height=4, bg="#020617", fg=TEXT_COLOR,
            selectbackground=BTN_BG, selectforeground=BTN_FG,
            borderwidth=0, highlightthickness=1, highlightbackground="#1E293B",
            font=("Segoe UI", 9)
        )
        self.clip_listbox.pack(side="left", fill="both", expand=True, padx=(0, 10))

        clip_btns = ctk.CTkFrame(list_row, fg_color="transparent")
        clip_btns.pack(side="right")
        self.make_btn(clip_btns, "+ Add Clips", self.add_videos, width=105, height=26).pack(pady=2)
        self.make_btn(clip_btns, "Move Up", lambda: self.move_clip(-1), width=105, height=26).pack(pady=2)
        self.make_btn(clip_btns, "Move Down", lambda: self.move_clip(1), width=105, height=26).pack(pady=2)
        self.make_btn(clip_btns, "Remove", self.remove_clip, width=105, height=26).pack(pady=2)

        # Card 2: Audio & Volume Sliders
        audio_card = ctk.CTkFrame(self, fg_color=CARD_COLOR, corner_radius=12)
        audio_card.pack(fill="x", padx=24, pady=6)

        aud_top = ctk.CTkFrame(audio_card, fg_color="transparent")
        aud_top.pack(fill="x", padx=14, pady=(10, 4))
        self.make_btn(aud_top, "2. Choose Second Audio", self.pick_audio, width=180, height=30).pack(side="left")
        self.audio_label = ctk.CTkLabel(aud_top, text="No second audio selected", text_color=MUTED_TEXT)
        self.audio_label.pack(side="left", padx=12)

        self.vid_vol_label = ctk.CTkLabel(audio_card, text="Video Audio Volume: 100%", text_color=TEXT_COLOR)
        self.vid_vol_label.pack(anchor="w", padx=14, pady=(4, 0))
        self.vid_vol = ctk.CTkSlider(
            audio_card, from_=0, to=150, number_of_steps=150,
            button_color=BTN_BG, progress_color=BTN_BG,
            command=lambda v: self.vid_vol_label.configure(text=f"Video Audio Volume: {int(v)}%")
        )
        self.vid_vol.set(100)
        self.vid_vol.pack(fill="x", padx=14, pady=(0, 6))

        self.sec_vol_label = ctk.CTkLabel(audio_card, text="Second Audio Volume: 100%", text_color=TEXT_COLOR)
        self.sec_vol_label.pack(anchor="w", padx=14)
        self.sec_vol = ctk.CTkSlider(
            audio_card, from_=0, to=150, number_of_steps=150,
            button_color=BTN_BG, progress_color=BTN_BG,
            command=lambda v: self.sec_vol_label.configure(text=f"Second Audio Volume: {int(v)}%")
        )
        self.sec_vol.set(100)
        self.sec_vol.pack(fill="x", padx=14, pady=(0, 10))

        # Card 3: Subtitle Style & Options
        sub_card = ctk.CTkFrame(self, fg_color=CARD_COLOR, corner_radius=12)
        sub_card.pack(fill="x", padx=24, pady=6)

        style_row = ctk.CTkFrame(sub_card, fg_color="transparent")
        style_row.pack(fill="x", padx=14, pady=(10, 6))

        ctk.CTkLabel(style_row, text="Color:", text_color=TEXT_COLOR).pack(side="left", padx=(0, 4))
        self.sub_color = ctk.CTkOptionMenu(
            style_row, values=list(COLOR_MAP.keys()), width=95,
            fg_color=BTN_BG, button_color=BTN_HOVER, text_color=BTN_FG
        )
        self.sub_color.set("White")
        self.sub_color.pack(side="left", padx=(0, 12))

        ctk.CTkLabel(style_row, text="Position:", text_color=TEXT_COLOR).pack(side="left", padx=(0, 4))
        self.sub_pos = ctk.CTkOptionMenu(
            style_row, values=list(POS_MAP.keys()), width=115,
            fg_color=BTN_BG, button_color=BTN_HOVER, text_color=BTN_FG
        )
        self.sub_pos.set("Lower Third")
        self.sub_pos.pack(side="left", padx=(0, 12))

        ctk.CTkLabel(style_row, text="Size:", text_color=TEXT_COLOR).pack(side="left", padx=(0, 4))
        self.sub_size = ctk.CTkEntry(style_row, width=55, fg_color="#020617", text_color=TEXT_COLOR)
        self.sub_size.insert(0, "96")
        self.sub_size.pack(side="left")

        cb_row1 = ctk.CTkFrame(sub_card, fg_color="transparent")
        cb_row1.pack(fill="x", padx=14, pady=2)
        ctk.CTkCheckBox(cb_row1, text="Keep original video audio", variable=self.keep_vid_audio_var, fg_color=BTN_BG).pack(side="left", padx=(0, 20))
        ctk.CTkCheckBox(cb_row1, text="Crop to fill vertical (no black bars)", variable=self.crop_var, fg_color=BTN_BG).pack(side="left")

        cb_row2 = ctk.CTkFrame(sub_card, fg_color="transparent")
        cb_row2.pack(fill="x", padx=14, pady=(2, 10))
        ctk.CTkCheckBox(cb_row2, text="Auto word-by-word subtitles", variable=self.subtitles_var, fg_color=BTN_BG).pack(side="left", padx=(0, 20))
        ctk.CTkCheckBox(cb_row2, text="Review/edit subtitles before export", variable=self.review_subs_var, fg_color=BTN_BG).pack(side="left")

        # Export & Progress Section
        action_row = ctk.CTkFrame(self, fg_color=BG_COLOR)
        action_row.pack(pady=(10, 6))
        self.create_btn = self.make_btn(action_row, "Create YouTube Short (.mp4)", self.start_render, width=240, height=42)
        self.create_btn.pack(side="left", padx=6)
        self.cancel_btn = self.make_btn(action_row, "Cancel", self.cancel_render, width=90, height=42)
        self.cancel_btn.configure(state="disabled")
        self.cancel_btn.pack(side="left", padx=6)

        self.progress_bar = ctk.CTkProgressBar(self, width=540, progress_color=BTN_BG)
        self.progress_bar.set(0)
        self.progress_bar.pack(pady=(4, 4))

        self.status_label = ctk.CTkLabel(self, text="Ready", text_color="#60A5FA", font=ctk.CTkFont(weight="bold"))
        self.status_label.pack()

    # --- Clip List Controls ---
    def refresh_clip_list(self):
        self.clip_listbox.delete(0, tk.END)
        for i, p in enumerate(self.video_paths, 1):
            self.clip_listbox.insert(tk.END, f"{i}. {os.path.basename(p)}")

    def add_videos(self):
        files = filedialog.askopenfilenames(
            title="Select Video Clips",
            filetypes=[("Video Files", "*.mp4 *.mov *.mkv *.avi *.webm")]
        )
        if files:
            self.video_paths.extend(files)
            self.refresh_clip_list()

    def move_clip(self, direction):
        sel = self.clip_listbox.curselection()
        if not sel:
            return
        idx = sel[0]
        new_idx = idx + direction
        if 0 <= new_idx < len(self.video_paths):
            self.video_paths[idx], self.video_paths[new_idx] = self.video_paths[new_idx], self.video_paths[idx]
            self.refresh_clip_list()
            self.clip_listbox.selection_set(new_idx)

    def remove_clip(self):
        sel = self.clip_listbox.curselection()
        if sel:
            self.video_paths.pop(sel[0])
            self.refresh_clip_list()

    def pick_audio(self):
        file = filedialog.askopenfilename(
            title="Select Second Audio",
            filetypes=[("Audio Files", "*.mp3 *.wav *.m4a")]
        )
        if file:
            self.audio_path = file
            self.audio_label.configure(text=os.path.basename(file), text_color=TEXT_COLOR)

    # --- Presets ---
    def save_preset(self):
        path = filedialog.asksaveasfilename(
            title="Save Template Preset", defaultextension=".json",
            initialfile="my_shorts_preset.json", filetypes=[("Preset JSON", "*.json")]
        )
        if not path:
            return
        data = {
            "vid_vol": int(self.vid_vol.get()),
            "sec_vol": int(self.sec_vol.get()),
            "keep_vid_audio": self.keep_vid_audio_var.get(),
            "crop": self.crop_var.get(),
            "subtitles": self.subtitles_var.get(),
            "review_subs": self.review_subs_var.get(),
            "sub_color": self.sub_color.get(),
            "sub_pos": self.sub_pos.get(),
            "sub_size": self.sub_size.get(),
        }
        with open(path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
        self.set_status("Template preset saved!", "#4ADE80")

    def load_preset(self):
        path = filedialog.askopenfilename(title="Load Template Preset", filetypes=[("Preset JSON", "*.json")])
        if not path:
            return
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        self.vid_vol.set(data.get("vid_vol", 100))
        self.vid_vol_label.configure(text=f"Video Audio Volume: {int(self.vid_vol.get())}%")
        self.sec_vol.set(data.get("sec_vol", 100))
        self.sec_vol_label.configure(text=f"Second Audio Volume: {int(self.sec_vol.get())}%")
        self.keep_vid_audio_var.set(data.get("keep_vid_audio", True))
        self.crop_var.set(data.get("crop", True))
        self.subtitles_var.set(data.get("subtitles", True))
        self.review_subs_var.set(data.get("review_subs", True))
        self.sub_color.set(data.get("sub_color", "White"))
        self.sub_pos.set(data.get("sub_pos", "Lower Third"))
        self.sub_size.delete(0, tk.END)
        self.sub_size.insert(0, str(data.get("sub_size", "96")))
        self.set_status("Template preset loaded!", "#4ADE80")

    # --- Subtitle Editor Popup ---
    def open_subtitle_editor(self, words_list):
        """Pauses render thread so user can fix any subtitle typos before exporting."""
        done_event = threading.Event()
        result = {"words": words_list, "cancelled": False}

        def show_dialog():
            win = ctk.CTkToplevel(self)
            win.title("Review & Edit Subtitles")
            win.geometry("460x520")
            win.configure(fg_color=BG_COLOR)
            win.grab_set()

            ctk.CTkLabel(
                win, text="Fix any typos on the right side of the | symbol:",
                text_color=TEXT_COLOR, font=ctk.CTkFont(weight="bold")
            ).pack(pady=(12, 6))

            box = ctk.CTkTextbox(win, width=420, height=390, fg_color="#0B1120", text_color=TEXT_COLOR)
            box.pack(padx=16, pady=6)
            for start, end, word in words_list:
                box.insert("end", f"{start:.2f}-{end:.2f} | {word}\n")

            def on_continue():
                updated = []
                for line in box.get("1.0", "end").splitlines():
                    if "|" not in line:
                        continue
                    times, text = line.split("|", 1)
                    text = text.strip()
                    if not text or "-" not in times:
                        continue
                    s, e = times.split("-", 1)
                    try:
                        updated.append((float(s.strip()), float(e.strip()), text))
                    except ValueError:
                        continue
                result["words"] = updated
                win.destroy()
                done_event.set()

            def on_cancel():
                result["cancelled"] = True
                win.destroy()
                done_event.set()

            btn_row = ctk.CTkFrame(win, fg_color=BG_COLOR)
            btn_row.pack(pady=10)
            self.make_btn(btn_row, "Continue Export", on_continue, width=150).pack(side="left", padx=8)
            self.make_btn(btn_row, "Cancel", on_cancel, width=100).pack(side="left", padx=8)
            win.protocol("WM_DELETE_WINDOW", on_cancel)

        self.after(0, show_dialog)
        done_event.wait()
        return result["words"], result["cancelled"]

    # --- Rendering ---
    def set_status(self, text, color="#FBBF24"):
        self.after(0, lambda: self.status_label.configure(text=text, text_color=color))

    def set_progress(self, val):
        self.after(0, lambda: self.progress_bar.set(val))

    def cancel_render(self):
        self.cancel_event.set()
        self.set_status("Cancelling...", "#F87171")

    def start_render(self):
        if not self.video_paths:
            messagebox.showwarning("Missing Videos", "Please add at least one video clip first.")
            return

        save_path = filedialog.asksaveasfilename(
            title="Save YouTube Short", defaultextension=".mp4",
            initialfile="my_short.mp4", filetypes=[("MP4 Video", "*.mp4")]
        )
        if not save_path:
            return

        self.cancel_event.clear()
        self.create_btn.configure(state="disabled")
        self.cancel_btn.configure(state="normal")
        self.set_progress(0)
        self.set_status("Loading video clips...")
        threading.Thread(target=self.render_video, args=(save_path,), daemon=True).start()

    def render_video(self, save_path):
        raw_clips = []
        second_audio = None
        temp_wav = None
        try:
            formatted_clips = []
            crop_to_fill = self.crop_var.get()

            for path in self.video_paths:
                if self.cancel_event.is_set():
                    raise RenderCancelled("Export cancelled.")
                clip = VideoFileClip(path)
                raw_clips.append(clip)
                formatted_clips.append(format_clip_for_shorts(clip, crop_to_fill))

            video = concatenate_videoclips(formatted_clips, method="compose")

            audio_tracks = []
            if self.keep_vid_audio_var.get() and video.audio is not None:
                vid_factor = self.vid_vol.get() / 100.0
                if vid_factor > 0:
                    audio_tracks.append(set_volume(video.audio, vid_factor))

            if self.audio_path:
                second_audio = AudioFileClip(self.audio_path)
                if second_audio.duration > video.duration:
                    second_audio = (
                        second_audio.subclipped(0, video.duration)
                        if MOVIEPY_V2 else second_audio.subclip(0, video.duration)
                    )
                sec_factor = self.sec_vol.get() / 100.0
                if sec_factor > 0:
                    audio_tracks.append(set_volume(second_audio, sec_factor))

            if len(audio_tracks) == 1:
                final_audio = audio_tracks[0]
            elif len(audio_tracks) > 1:
                final_audio = CompositeAudioClip(audio_tracks)
            else:
                final_audio = None

            if final_audio is not None:
                video = video.with_audio(final_audio) if MOVIEPY_V2 else video.set_audio(final_audio)
            else:
                video = video.without_audio()

            if self.subtitles_var.get() and final_audio is not None:
                self.set_status("Generating automatic subtitles...")
                from faster_whisper import WhisperModel

                fd, temp_wav = tempfile.mkstemp(suffix=".wav")
                os.close(fd)
                final_audio.write_audiofile(temp_wav, fps=16000, logger=None)

                audio_np = load_wav_as_float32(temp_wav)
                model = WhisperModel("base", device="cpu", compute_type="int8")
                segments, _ = model.transcribe(audio_np, word_timestamps=True)

                words_list = []
                for seg in segments:
                    if not seg.words:
                        continue
                    for w in seg.words:
                        clean = w.word.strip().strip(".,!?;:\"").lower()
                        if clean:
                            words_list.append((w.start, w.end, clean))

                if words_list and self.review_subs_var.get():
                    self.set_status("Waiting for subtitle review...")
                    words_list, cancelled = self.open_subtitle_editor(words_list)
                    if cancelled:
                        raise RenderCancelled("Export cancelled.")

                if words_list:
                    color_rgba = COLOR_MAP.get(self.sub_color.get(), (255, 255, 255, 255))
                    y_ratio = POS_MAP.get(self.sub_pos.get(), 0.72)
                    try:
                        font_size = int(self.sub_size.get())
                    except ValueError:
                        font_size = 96

                    sub_clips = [
                        make_word_subtitle_clip(w, s, e, color_rgba, font_size, y_ratio)
                        for s, e, w in words_list
                    ]
                    video = CompositeVideoClip([video] + sub_clips)

            self.set_status("Exporting MP4 video...")
            logger = AppProgressLogger(self.set_progress, self.cancel_event)
            video.write_videofile(save_path, fps=30, codec="libx264", audio_codec="aac", logger=logger)
            video.close()

            self.after(0, lambda: self.finish_render(True, save_path))
        except RenderCancelled:
            self.after(0, lambda: self.finish_render(False, "Export cancelled.", cancelled=True))
        except Exception as e:
            err_msg = str(e)
            self.after(0, lambda msg=err_msg: self.finish_render(False, msg))
        finally:
            for c in raw_clips:
                c.close()
            if second_audio:
                second_audio.close()
            if temp_wav and os.path.exists(temp_wav):
                os.remove(temp_wav)

    def finish_render(self, success, info, cancelled=False):
        self.create_btn.configure(state="normal")
        self.cancel_btn.configure(state="disabled")
        if success:
            self.set_progress(1.0)
            self.set_status("Done! Video saved.", "#4ADE80")
            messagebox.showinfo("Success", f"Your Short was saved to:\n{info}")
        elif cancelled:
            self.set_progress(0)
            self.set_status("Cancelled", "#94A3B8")
        else:
            self.set_progress(0)
            self.set_status("Error occurred", "#F87171")
            messagebox.showerror("Error", info)


if __name__ == "__main__":
    app = ShortsMakerPro()
    app.mainloop()
