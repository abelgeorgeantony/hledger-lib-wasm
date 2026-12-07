module Data.Encoding (DynEncoding, encodingFromStringExplicit) where
data DynEncoding = DynEncoding deriving Show
encodingFromStringExplicit :: String -> Maybe DynEncoding
encodingFromStringExplicit _ = Nothing
