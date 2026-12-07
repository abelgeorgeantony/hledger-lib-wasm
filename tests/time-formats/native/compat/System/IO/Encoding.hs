{-# LANGUAGE ImplicitParams #-}
module System.IO.Encoding (hGetContents) where
import qualified System.IO as IO
import Data.Encoding (DynEncoding)
hGetContents :: (?enc :: DynEncoding) => IO.Handle -> IO String
hGetContents = IO.hGetContents
