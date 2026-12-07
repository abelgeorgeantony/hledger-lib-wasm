-- Native stand-in for GHC.Wasm.Prim, so bridge/Main.hs can be compiled and exercised by the
-- native Haskell tests without the WASM toolchain. Only the two functions Main.hs uses.
module GHC.Wasm.Prim (JSString(..), toJSString, fromJSString) where

newtype JSString = JSString String

toJSString :: String -> JSString
toJSString = JSString

fromJSString :: JSString -> String
fromJSString (JSString s) = s
