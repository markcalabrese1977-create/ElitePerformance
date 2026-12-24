// Utilities/StringExtensions.swift
import Foundation

extension String {
    /// Returns the string if non-empty, otherwise nil.
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
    /// Converts a camelCase string to space-separated words with the first letter capitalized.
    /// e.g. "lowBack" → "Low Back"
    func camelCaseToWords() -> String {
        var result = ""
        for char in self {
            if char.isUppercase, !result.isEmpty {
                result += " "
            }
            result += String(char)
        }
        return result.prefix(1).uppercased() + result.dropFirst()
    }

    /// The string with its indefinite article: "a B", "an A". A single letter goes by the sound of its name
    /// (A, E, F, H, I, L, M, N, O, R, S, X take "an"); a longer word by its first letter ("a deload").
    var withIndefiniteArticle: String {
        guard let first = uppercased().first else { return self }
        let an = count == 1 ? "AEFHILMNORSX" : "AEIOU"
        return "\(an.contains(first) ? "an" : "a") \(self)"
    }
}
