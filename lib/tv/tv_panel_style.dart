import 'package:flutter/material.dart';

abstract final class TvPanelStyle {
  static const surface = Color(0xC70F141B);
  static const edge = Color(0xA60F141B);
  static const gradient = LinearGradient(
    colors: [surface, surface, edge],
    stops: [0, 0.9, 1],
  );
  static const raised = Color(0xC7222A34);
  static const selected = Color(0x267D90A8);
  static const focusFill = Color(0xCCFFFFFF);
  static const focusText = Color(0xFF161D26);

  static const text = Color(0xFFF2F2F2);
  static const secondaryText = Color(0xFFD4D4D4);
  static const mutedText = Color(0xFFB8B8B8);
  static const solidSurface = Color(0xFF24282E);
  static const settingsTitle = TextStyle(
    fontSize: 20,
    fontWeight: FontWeight.w600,
    color: text,
  );
  static const settingsItem = TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w500,
    color: text,
  );
  static const settingsBody = TextStyle(fontSize: 14, color: secondaryText);
  static const settingsNote = TextStyle(fontSize: 13, color: mutedText);
  static const settingsAction = TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.w500,
  );
}
