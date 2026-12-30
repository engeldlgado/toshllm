// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct AgentContinuationCard: View {
    let limit: Int
    let continueAction: () -> Void
    let stopAction: () -> Void
    @EnvironmentObject private var loc: Localizer

    static func limitMessage(limit: Int, loc: Localizer) -> String {
        loc.t("El agente alcanzó el límite de turnos (%@). ¿Continuar?",
              "The agent reached its %@-turn limit. Continue?",
              "\(limit)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(Self.limitMessage(limit: limit, loc: loc),
                  systemImage: "arrow.clockwise.circle")
                .font(.callout)
            HStack {
                Button(loc.t("Continuar", "Continue"), systemImage: "play.fill",
                       action: continueAction)
                    .buttonStyle(.borderedProminent)
                Button(loc.t("Detener", "Stop"), systemImage: "stop.fill",
                       role: .destructive, action: stopAction)
                    .glassButton()
            }
        }
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.25)))
        .accessibilityElement(children: .contain)
    }
}
