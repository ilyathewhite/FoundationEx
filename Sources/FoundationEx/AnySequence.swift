//
//  AnySequence.swift
//  Rocket Insights
//
//  Created by Ilya Belenkiy on 12/14/22.
//

public extension AnySequence {
    func mapAsSequence<T>(_ transform: @escaping (Element) throws -> T) rethrows -> AnySequence<T> {
        AnySequence<T> {
            var iterator: Iterator? = makeIterator()
            return AnyIterator<T> {
                guard let value = iterator?.next() else { return nil }
                do {
                    return try transform(value)
                }
                catch {
                    iterator = nil
                    return nil
                }
            }
        }
    }

    func filterAsSequence(_ isIncluded: @escaping (Element) -> Bool) -> AnySequence<Element> {
        AnySequence(lazy.filter(isIncluded))
    }
}
