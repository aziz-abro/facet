// Known CSS properties. Names map '_' -> '-'. Inline logical properties resolve dynamically against direction.
#pragma once
#include "base.h"
#define FACET_PROPS(X) \
  X(color) X(font_size) X(font_weight) X(font_style) X(font_family) X(font) X(line_height) X(letter_spacing) X(text_align) \
  X(white_space) X(word_break) X(overflow_wrap) X(text_transform) X(visibility) X(cursor) X(pointer_events) X(list_style_type) X(list_style) \
  X(direction) X(user_select) X(fill) X(stroke) X(stroke_width) X(fill_opacity) X(stroke_opacity) X(stroke_linecap) X(stroke_linejoin) \
  X(stroke_dasharray) X(stroke_dashoffset) X(fill_rule) X(clip_rule) X(text_shadow) X(tab_size) \
  X(display) X(position) X(float_) X(overflow) X(overflow_x) X(overflow_y) X(box_sizing) \
  X(width) X(height) X(min_width) X(min_height) X(max_width) X(max_height) X(aspect_ratio) \
  X(margin) X(margin_top) X(margin_right) X(margin_bottom) X(margin_left) X(margin_x) X(margin_y) \
  X(padding) X(padding_top) X(padding_right) X(padding_bottom) X(padding_left) X(padding_x) X(padding_y) \
  X(inset) X(top) X(right) X(bottom) X(left) X(inset_x) X(inset_y) \
  X(border) X(border_top) X(border_right) X(border_bottom) X(border_left) X(border_width) X(border_style) X(border_color) \
  X(border_top_width) X(border_right_width) X(border_bottom_width) X(border_left_width) \
  X(border_top_style) X(border_right_style) X(border_bottom_style) X(border_left_style) \
  X(border_top_color) X(border_right_color) X(border_bottom_color) X(border_left_color) \
  X(border_radius) X(border_top_left_radius) X(border_top_right_radius) X(border_bottom_right_radius) X(border_bottom_left_radius) \
  X(flex) X(flex_grow) X(flex_shrink) X(flex_basis) X(flex_direction) X(flex_wrap) X(flex_flow) X(order) \
  X(justify_content) X(align_items) X(align_self) X(align_content) X(justify_items) X(justify_self) X(place_items) X(place_content) X(place_self) \
  X(gap) X(row_gap) X(column_gap) X(z_index) X(opacity) X(background) X(background_color) X(background_image) X(background_position) \
  X(background_position_x) X(background_position_y) X(background_size) X(background_repeat) X(background_clip) X(background_attachment) X(box_shadow) \
  X(transform) X(transform_origin) X(translate) X(scale) X(rotate) X(filter) X(backdrop_filter) X(scroll_snap_type) X(scroll_snap_align) X(scroll_snap_stop) X(overscroll_behavior) X(overscroll_behavior_x) X(overscroll_behavior_y) X(object_fit) X(object_position) \
  X(outline) X(outline_width) X(outline_style) X(outline_color) X(outline_offset) X(text_decoration) X(text_decoration_line) \
  X(text_overflow) X(line_clamp) X(vertical_align) X(content) X(clip_path) X(mask_image) X(mask_size) X(mask_position) \
  X(grid_template_columns) X(grid_template_rows) X(grid_auto_rows) X(grid_auto_columns) X(grid_template_areas) X(grid_template) X(grid_column) X(grid_row) X(grid_column_start) X(grid_column_end) \
  X(grid_row_start) X(grid_row_end) X(grid_area) X(animation) X(animation_name) X(animation_duration) X(animation_delay) X(animation_iteration_count) \
  X(animation_fill_mode) X(animation_direction) X(animation_timing_function) X(animation_play_state) X(will_change) X(isolation) X(stop_color) X(stop_opacity) \
  X(transition) X(transition_property) X(transition_duration) X(transition_delay) X(transition_timing_function) X(scrollbar_width) X(appearance) X(all) \
  X(margin_inline_start) X(margin_inline_end) X(padding_inline_start) X(padding_inline_end) X(inset_inline_start) X(inset_inline_end) \
  X(border_inline_start) X(border_inline_end) X(border_inline_start_width) X(border_inline_end_width) \
  X(border_inline_start_style) X(border_inline_end_style) X(border_inline_start_color) X(border_inline_end_color) \
  X(border_start_start_radius) X(border_start_end_radius) X(border_end_start_radius) X(border_end_end_radius)
namespace facet {
enum class P : uint16_t { None, Custom,
#define X(n) n,
  FACET_PROPS(X)
#undef X
  Count };
P propFromName(sv name);          // vendor prefixes and logical names resolved
bool isInherited(P p);
}
